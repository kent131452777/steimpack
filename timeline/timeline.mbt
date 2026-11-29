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
/// Each active source retains its time coverage, last observed rate and distinct
/// UTC minutes that its records explicitly mark with second 60.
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
  leap_minutes : Array[Int64]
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
/// The insertion index in a sorted, unique history counts minutes strictly
/// before the queried minute. Its own leap second is still part of that minute.
fn leaps_before(leap_minutes : Array[Int64], minute : Int64) -> Int32 {
  match leap_minutes.binary_search(minute) {
    Ok(index) | Err(index) => index
  }
}

///|
/// Whole seconds fit in Int64 throughout the Gregorian years 1 through 9999.
/// Scale to nanoseconds in BigInt to preserve that range.
fn difference(
  actual : Stamp,
  reference : Stamp,
  leap_seconds : Int32,
) -> @bigint.BigInt {
  let minutes = actual.minute - reference.minute
  let seconds = minutes * 60L +
    (actual.second - reference.second).to_int64() +
    leap_seconds.to_int64()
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
/// outside years 1 through 9999 yield Unassessed and clear that baseline,
/// including its observed leap seconds.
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
  let finish = stamp(end)
  // time_at advances by a physical sample duration. Its civil result accounts
  // for an explicitly labelled starting second when crossing into a new minute.
  let start_leap = if start.second == 60 && finish.minute > start.minute {
    1
  } else {
    0
  }
  let duration_ns = difference(finish, start, start_leap)
  let previous = self.sources.get(id)
  let leap_minutes = match previous {
    Some(cursor) => cursor.leap_minutes
    None => []
  }
  if start.second == 60 &&
    leap_minutes.binary_search(start.minute) is Err(index) {
    leap_minutes.insert(index, start.minute)
  }
  let current = { start, duration_ns, last_rate: header.rate, leap_minutes, }
  let events = []
  guard previous is Some(cursor) else {
    self.sources[id] = current
    return events
  }
  let leap_seconds = leaps_before(leap_minutes, start.minute) -
    leaps_before(leap_minutes, cursor.start.minute)
  let delta = difference(start, cursor.start, leap_seconds) - cursor.duration_ns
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
    { ..cursor, last_rate: header.rate, }
  }
  events
}
