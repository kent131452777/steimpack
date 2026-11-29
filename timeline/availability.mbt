///|
/// The half-open UTC extent of a final archive span. Durations are physical
/// nanoseconds. covered_ns counts the union of records and bridged_ns counts
/// the uncovered gaps accepted by the tolerance within that extent.
#derive(Eq)
pub(all) struct AvailabilitySpan {
  source_id : String
  start : @wave.SampleTime
  end_exclusive : @wave.SampleTime
  covered_ns : @bigint.BigInt
  bridged_ns : @bigint.BigInt
}

///|
priv struct ArchiveSource {
  records : Array[ArchiveInterval]
  leap_minutes : @hashset.HashSet[Int64]
}

///|
priv struct ArchiveInterval {
  start : Stamp
  // UTC minutes are still 60 seconds here. Add only the learned leaps
  // preceding this record's start to recover its physical exclusive end.
  nominal_end_ns : @bigint.BigInt
  offset : UInt64?
}

///|
/// Final coverage and records whose endpoints exceed the complete calendar.
#derive(Eq)
pub(all) enum AvailabilityRow {
  Span(AvailabilitySpan)
  UnassessedRecord(
    String,
    start~ : @wave.SampleTime,
    offset~ : UInt64?,
    reason~ : String,
  )
}

///|
/// The first minute beyond the supported proleptic Gregorian calendar.
let calendar_minutes : Int64 = stamp({
    year: 10000,
    day: 1,
    hour: 0,
    minute: 0,
    second: 0,
    nanosecond: 0,
  }).minute

///|
let calendar_end_ns : @bigint.BigInt = @bigint.BigInt::from_int64(
    calendar_minutes * 60L,
  ) *
  1000000000N

///|
const CALENDAR_OVERFLOW : String = "sample timestamp exceeds year 9999"

///|
/// Final availability of an interleaved archive. Retains only two timestamps
/// per nonempty physical interval and distinct leap minutes for each source.
struct Availability {
  sources : Map[String, ArchiveSource]
  tolerance_ns : @bigint.BigInt
}

///|
pub fn Availability::new(tolerance_ns~ : UInt64 = 0UL) -> Availability {
  { sources: Map([]), tolerance_ns: @bigint.BigInt::from_uint64(tolerance_ns), }
}

///|
fn Availability::source(self : Availability, id : String) -> ArchiveSource {
  self.sources.get_or_init(id, fn() {
    { records: [], leap_minutes: @hashset.HashSet([]), }
  })
}

///|
/// Read one parsed record of any encoding. An unassessed record returns its
/// reason. Only assessed, nonempty intervals add coverage. Every valid :60
/// start identifies a leap minute, including those on header-only records.
/// An end near the calendar limit can depend on later labels. Its original
/// byte offset, if supplied, accompanies the deferred issue in finish_report.
pub fn Availability::step(
  self : Availability,
  record : @mseed.Record,
  offset? : UInt64,
) -> String? {
  let header = record.header
  let time = @wave.SampleTime::from_header(header)
  if header.second == 60 {
    let minute = try {
      time.validate()
      Some(stamp(time).minute)
    } catch {
      _ => None
    }
    if minute is Some(marked) {
      self.source(header.source_id).leap_minutes.insert(marked)
    }
  }
  let duration = try {
    guard has_sample_timing(record) else { return None }
    time.validate()
    @wave.sample_duration_ns(header.rate, record.sample_count.to_int64())
  } catch {
    @wave.InvalidWaveform(reason) => return Some(reason)
  }
  if duration == 0N {
    return None
  }
  let start = stamp(time)
  let nominal_end_ns = instant_ns(start, 0L) + duration
  let pending_offset = if nominal_end_ns >= calendar_end_ns {
    // Even if every remaining civil minute were marked, the calendar would
    // gain at most one physical second per minute, including the start minute.
    let remaining = @bigint.BigInt::from_int64(calendar_minutes - start.minute)
    if nominal_end_ns >= calendar_end_ns + remaining * 1000000000N {
      return Some(CALENDAR_OVERFLOW)
    }
    offset
  } else {
    None
  }
  self.source(header.source_id).records.push({
    start,
    nominal_end_ns,
    offset: pending_offset,
  })
  None
}

///|
priv struct LeapLabel {
  minute : Int64
  physical_second : Int64
}

///|
priv struct PhysicalInterval {
  start : @bigint.BigInt
  end_exclusive : @bigint.BigInt
}

///|
/// Map a physical nanosecond back to civil UTC. A leap's physical second
/// names :60. For ordinary seconds subtract the preceding leap count.
fn utc_at(ns : @bigint.BigInt, leaps : Array[LeapLabel]) -> @wave.SampleTime {
  let second = (ns / 1000000000N).to_int64()
  let (civil_second, in_leap) = match
    leaps.binary_search_by(leap => leap.physical_second.compare(second)) {
    Ok(i) => (leaps[i].minute * 60L + 59L, true)
    Err(i) => (second - i.to_int64(), false)
  }
  let epoch : @wave.SampleTime = {
    year: 1,
    day: 1,
    hour: 0,
    minute: 0,
    second: 0,
    nanosecond: 0,
  }
  // Snapshot validation has placed this instant inside the labelled calendar.
  let civil = try! @wave.time_at(epoch, 1.0, civil_second)
  {
    ..civil,
    second: if in_leap {
      60
    } else {
      civil.second
    },
    nanosecond: (ns % 1000000000N).to_int(),
  }
}

///|
fn ArchiveSource::spans(
  self : ArchiveSource,
  id : String,
  tolerance : @bigint.BigInt,
  deferred : Array[AvailabilityRow],
) -> Iter[AvailabilitySpan] {
  let minutes = self.leap_minutes.to_array()
  minutes.sort()
  let leaps = minutes.mapi(fn(i, minute) {
    { minute, physical_second: (minute + 1L) * 60L + i.to_int64(), }
  })
  let limit = calendar_end_ns +
    @bigint.BigInt::from_int(leaps.length()) * 1000000000N
  let ordered : Array[PhysicalInterval] = []
  for record in self.records {
    let prior = match minutes.binary_search(record.start.minute) {
      Ok(i) | Err(i) => i.to_int64()
    }
    let start = instant_ns(record.start, prior)
    let end = record.nominal_end_ns +
      @bigint.BigInt::from_int64(prior) * 1000000000N
    if end >= limit {
      deferred.push(
        UnassessedRecord(
          id,
          start=utc_at(start, leaps),
          offset=record.offset,
          reason=CALENDAR_OVERFLOW,
        ),
      )
    } else {
      ordered.push({ start, end_exclusive: end, })
    }
  }
  ordered.sort_by((a, b) => a.start.compare(b.start))
  let mut at = 0
  Iter(fn() {
    guard at < ordered.length() else { return None }
    let start = ordered[at].start
    let mut end = ordered[at].end_exclusive
    let mut bridged = 0N
    at += 1
    while at < ordered.length() {
      let next = ordered[at]
      let gap = next.start - end
      if gap > tolerance {
        break
      }
      if gap > 0N {
        bridged += gap
      }
      if next.end_exclusive > end {
        end = next.end_exclusive
      }
      at += 1
    }
    Some({
      source_id: id,
      start: utc_at(start, leaps),
      end_exclusive: utc_at(end, leaps),
      covered_ns: end - start - bridged,
      bridged_ns: bridged,
    })
  })
}

///|
/// Snapshot all records contributed so far. Deferred unassessed records
/// precede the spans. Spans are ordered by source ID, then start. Touching or
/// overlapping records are united. A positive gap up to and including the
/// tolerance joins spans and adds to bridged_ns.
/// Each iterator is independent of subsequent steps and snapshots.
///
/// For n input records, collecting headers is amortized O(n). Sorting and
/// querying per-source leap labels and intervals takes O(n log n) overall,
/// including iteration, with O(n) storage for timing metadata.
pub fn Availability::finish_report(
  self : Availability,
) -> Iter[AvailabilityRow] {
  let ids = self.sources.keys().to_array()
  ids.sort()
  let deferred : Array[AvailabilityRow] = []
  let sources = ids.map(id => {
    self.sources[id].spans(id, self.tolerance_ns, deferred)
  })
  deferred.iter().concat(sources.iter().flatten().map(span => Span(span)))
}

///|
/// Snapshot the assessed spans only. Use finish_report to also inspect
/// records whose physical endpoints exceeded the final per-source calendar.
pub fn Availability::finish(self : Availability) -> Iter[AvailabilitySpan] {
  self
  .finish_report()
  .filter_map(fn(row) {
    match row {
      Span(span) => Some(span)
      UnassessedRecord(_, ..) => None
    }
  })
}
