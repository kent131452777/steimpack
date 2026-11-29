///|
/// The first field of every event is the source identifier. A gap or overlap
/// carries the actual start minus the expected exclusive end in nanoseconds.
/// A rate change carries both rates as encoded, and unassessed data carries
/// the reason its timing could not be determined.
#derive(Eq, @debug.Debug)
pub(all) enum Event {
  Gap(String, @bigint.BigInt)
  Overlap(String, @bigint.BigInt)
  RateChange(String, previous_rate~ : Double, sample_rate~ : Double)
  Unassessed(String, String)
}

///|
/// Continuity state for an interleaved stream of parsed miniSEED records.
/// Each active source retains its time coverage and last observed rate.
struct Tracker {
  tolerance_ns : @bigint.BigInt
  sources : Map[String, Coverage]
}

///|
/// Deviations up to and including the nonnegative tolerance are accepted.
pub fn Tracker::new(tolerance_ns~ : UInt64 = 0UL) -> Tracker {
  { tolerance_ns: @bigint.BigInt::from_uint64(tolerance_ns), sources: Map([]), }
}

///|
priv struct Stamp {
  minute : Int64
  second : Int32
  nanosecond : Int32
}

///|
priv struct Coverage {
  start : Stamp
  duration_ns : @bigint.BigInt
  last_rate : Double
  leap_minute : Int64?
}

///|
fn stamp(time : @wave.SampleTime) -> Stamp {
  let y = time.year - 1
  let days = 365 * y + y / 4 - y / 100 + y / 400 + time.day - 1
  {
    minute: days.to_int64() * 1440L + (time.hour * 60 + time.minute).to_int64(),
    second: time.second,
    nanosecond: time.nanosecond,
  }
}

///|
/// An explicit leap label adds a 61st second to its minute. Civil minutes
/// elsewhere have 60 seconds. Use BigInt after computing the whole seconds,
/// so even the full supported Gregorian calendar fits.
fn difference(
  actual : Stamp,
  reference : Stamp,
  leap_minute : Int64?,
) -> @bigint.BigInt {
  let minutes = actual.minute - reference.minute
  let mut seconds = minutes * 60L +
    (actual.second - reference.second).to_int64()
  if minutes != 0L {
    let (first, last, sign) = if minutes > 0L {
      (reference, actual, 1L)
    } else {
      (actual, reference, -1L)
    }
    if first.second == 60 {
      seconds += sign
    }
    if leap_minute is Some(leap) &&
      first.minute <= leap &&
      leap < last.minute &&
      (leap != first.minute || first.second != 60) {
      seconds += sign
    }
  }
  @bigint.BigInt::from_int64(seconds) * 1000000000N +
  @bigint.BigInt::from_int(actual.nanosecond - reference.nanosecond)
}

///|
fn same_rate(a : Double, b : Double) -> Bool {
  if (a < 0.0) == (b < 0.0) {
    return a == b
  }
  let (hz, period) = if a > 0.0 { (a, -b) } else { (b, -a) }
  1.0 / hz == period || 1.0 / period == hz
}

///|
fn Tracker::unassessed(
  self : Tracker,
  id : String,
  reason : String,
) -> Array[Event] {
  self.sources.remove(id)
  [Unassessed(id, reason)]
}

///|
/// Process a parsed record in input order using header timing for every
/// encoding. A source's first data record establishes its baseline. Empty
/// header-only records are skipped. Unknown counts, unknown rates and dates
/// outside years 1 through 9999 yield Unassessed and clear that baseline.
///
/// The exclusive end is one sample interval past the final sample, rounded by
/// `@wave.time_at` to the nearest nanosecond. A contained or repeated record
/// cannot shorten the covered interval. A timing event precedes any change
/// from the preceding input rate for that source. Positive hertz and negative
/// seconds per sample are accepted as equivalent reciprocal representations.
pub fn Tracker::step(self : Tracker, record : @mseed.Record) -> Array[Event] {
  let header = record.header
  let id = header.source_id
  if record.sample_count == 0 &&
    record.payload.is_empty() &&
    (record.version == 2 || (record.encoding == 0 && header.rate == 0.0)) {
    return []
  }
  if record.sample_count <= 0 {
    return self.unassessed(id, "sample count is unknown")
  }
  if header.rate == 0.0 || !header.rate.is_finite() {
    return self.unassessed(id, "sample rate is zero or nonfinite")
  }
  let time : @wave.SampleTime = {
    year: header.year,
    day: header.day,
    hour: header.hour,
    minute: header.minute,
    second: header.second,
    nanosecond: header.nanosecond,
  }
  let end = @wave.time_at(time, header.rate, record.sample_count.to_int64()) catch {
    @wave.InvalidWaveform(reason) => return self.unassessed(id, reason)
  }
  let start = stamp(time)
  let duration_ns = difference(stamp(end), start, None)
  let previous = self.sources.get(id)
  let leap_minute = if start.second == 60 {
    Some(start.minute)
  } else if previous is Some(cursor) {
    cursor.leap_minute
  } else {
    None
  }
  let current = { start, duration_ns, last_rate: header.rate, leap_minute, }
  let events = []
  guard previous is Some(cursor) else {
    self.sources[id] = current
    return events
  }
  let delta = difference(start, cursor.start, cursor.leap_minute) -
    cursor.duration_ns
  if delta > self.tolerance_ns {
    events.push(Gap(id, delta))
  } else if -delta > self.tolerance_ns {
    events.push(Overlap(id, delta))
  }
  if !same_rate(cursor.last_rate, header.rate) {
    events.push(
      RateChange(id, previous_rate=cursor.last_rate, sample_rate=header.rate),
    )
  }
  // Compare exclusive ends using the new duration, even when the deviation
  // was within tolerance. Never move the frontier back on contained input.
  self.sources[id] = if delta + duration_ns > 0N {
    current
  } else {
    { ..cursor, last_rate: header.rate, leap_minute, }
  }
  events
}
