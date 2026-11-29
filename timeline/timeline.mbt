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
#derive(Eq)
priv struct Stamp {
  minute : Int64
  second : Int32
  nanosecond : Int32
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
/// Whole seconds fit in Int64 throughout the Gregorian years 1 through 9999.
/// Scale to nanoseconds in BigInt to preserve that range.
fn instant_ns(time : Stamp, leap_seconds : Int64) -> @bigint.BigInt {
  let seconds = time.minute * 60L + time.second.to_int64() + leap_seconds
  @bigint.BigInt::from_int64(seconds) * 1000000000N +
  @bigint.BigInt::from_int(time.nanosecond)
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
/// `@wave.time_at` to the nearest nanosecond. New leap labels apply to all
/// earlier records before comparing this start with their furthest end. A
/// contained or repeated record cannot shorten coverage. A timing event
/// precedes any change from the preceding input rate for that source.
/// Positive hertz and negative seconds per sample are accepted as equivalent
/// reciprocal representations.
pub fn Tracker::step(self : Tracker, record : @mseed.Record) -> Array[Event] {
  let header = record.header
  let id = header.source_id
  let found = record_interval(record) catch {
    @wave.InvalidWaveform(reason) => return self.unassessed(id, reason)
  }
  guard found is Some(interval) else { return [] }
  let start = interval.start
  let coverage = self.sources.get_or_init(id, fn() {
    { candidates: [], leap_minutes: [], last_rate: header.rate, }
  })
  let prior_leaps = coverage.observe_start(start)
  let events = []
  if coverage.candidates is [furthest, ..] {
    let delta = instant_ns(start, prior_leaps) - furthest.end_ns
    if delta > self.tolerance_ns {
      events.push(Gap(id, delta))
    } else if -delta > self.tolerance_ns {
      events.push(Overlap(id, delta))
    }
  }
  if !same_rate(coverage.last_rate, header.rate) {
    events.push(
      RateChange(id, previous_rate=coverage.last_rate, sample_rate=header.rate),
    )
  }
  coverage.last_rate = header.rate
  coverage.include_end({
    start_minute: start.minute,
    end_ns: interval.end_ns(prior_leaps),
  })
  events
}
