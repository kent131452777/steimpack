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
  records : Array[RecordInterval]
  leap_minutes : @hashset.HashSet[Int64]
}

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
/// Calendar validation and nanosecond rounding are those of @wave.time_at.
pub fn Availability::step(
  self : Availability,
  record : @mseed.Record,
) -> String? {
  let header = record.header
  if header.second == 60 {
    let time = @wave.SampleTime::from_header(header)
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
  let candidate = record_interval(record) catch {
    @wave.InvalidWaveform(reason) => return Some(reason)
  }
  if candidate is Some(interval) && interval.start != interval.finish {
    self.source(header.source_id).records.push(interval)
  }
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
  // Accepted nominal endpoints are within year 9999. Accounting for
  // intervening positive leaps can only move their civil dates earlier.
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
) -> Iter[AvailabilitySpan] {
  let minutes = self.leap_minutes.to_array()
  minutes.sort()
  let leaps = minutes.mapi(fn(i, minute) {
    { minute, physical_second: (minute + 1L) * 60L + i.to_int64(), }
  })
  let ordered : Array[PhysicalInterval] = self.records.map(fn(record) {
    let prior = match minutes.binary_search(record.start.minute) {
      Ok(i) | Err(i) => i.to_int64()
    }
    {
      start: instant_ns(record.start, prior),
      end_exclusive: record.end_ns(prior),
    }
  })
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
/// Snapshot all records contributed so far. Spans arrive in ascending source
/// ID and start order. Touching or overlapping records are united. A positive
/// gap up to and including tolerance joins spans and adds to bridged_ns.
/// Each iterator is independent of subsequent steps and snapshots.
///
/// For n input records, collecting headers is amortized O(n). Sorting and
/// querying per-source leap labels and intervals takes O(n log n) overall,
/// including iteration, with O(n) storage for timing metadata.
pub fn Availability::finish(self : Availability) -> Iter[AvailabilitySpan] {
  let ids = self.sources.keys().to_array()
  ids.sort()
  let sources = ids.map(id => self.sources[id].spans(id, self.tolerance_ns))
  sources.iter().flatten()
}
