///|
/// A half-open interval of UTC sample labels, with optional bounds.
struct TimeWindow {
  from : SampleTime?
  until : SampleTime?
}

///|
/// Validate the dates and order of the bounds. Equal bounds select nothing.
pub fn TimeWindow::new(
  from? : SampleTime,
  until? : SampleTime,
) -> TimeWindow raise WaveformError {
  if from is Some(lo) {
    lo.validate()
  }
  if until is Some(hi) {
    hi.validate()
    if from is Some(lo) && hi < lo {
      raise InvalidWaveform("time window end precedes its start")
    }
  }
  { from, until, }
}

///|
priv enum WindowSelection {
  HeaderPoint
  Samples(Int32, Int32)
}

///|
/// Find the first index at or after `bound`. Sample labels are monotone,
/// including ties after rounding and a record's own explicit leap second.
fn lower_bound(
  start : SampleTime,
  rate : Double,
  count : Int32,
  first : Int32,
  bound : SampleTime,
) -> Int32 {
  if bound <= start {
    return 0
  }
  let mut low = first.max(1)
  let mut high = count
  while low < high {
    let mid = low + (high - low) / 2
    // The caller validated the start and rate, and mid is positive. An
    // unrepresentable timestamp therefore lies beyond every valid bound.
    let before = (time_at(start, rate, mid.to_int64()) < bound) catch {
      InvalidWaveform(_) => false
    }
    if before {
      low = mid + 1
    } else {
      high = mid
    }
  }
  low
}

///|
fn TimeWindow::select_record(
  self : TimeWindow,
  record : @mseed.Record,
) -> WindowSelection raise WaveformError {
  if self.from is Some(lo) && self.until == Some(lo) {
    return Samples(0, 0)
  }
  let start = SampleTime::from_header(record.header)
  let bounded = self.from is Some(_) || self.until is Some(_)
  if bounded {
    start.validate()
    if self.until is Some(hi) && start >= hi {
      return Samples(0, 0)
    }
  }
  let count = record.sample_count
  if count <= 0 {
    guard count == 0 && record.payload.is_empty() else {
      raise InvalidWaveform(
        "cannot select by time when the sample count is unknown",
      )
    }
    guard record.version == 2 ||
      (record.encoding == 0 && record.header.rate == 0.0) else {
      raise InvalidWaveform(
        "a header-only miniSEED 3 record must use zero encoding and rate",
      )
    }
    return if self.from is Some(lo) && start < lo {
      Samples(0, 0)
    } else {
      HeaderPoint
    }
  }
  if !bounded {
    return Samples(0, count)
  }
  let rate = record.header.rate
  guard count == 1 || (rate.is_finite() && rate != 0.0) else {
    raise InvalidWaveform(
      "cannot select multiple samples by time when the sample rate is zero or nonfinite",
    )
  }
  let first = match self.from {
    None => 0
    Some(lo) => lower_bound(start, rate, count, 0, lo)
  }
  let end = match self.until {
    None => count
    Some(hi) => lower_bound(start, rate, count, first, hi)
  }
  Samples(first, end)
}

///|
/// Return the zero-based half-open sample range. Header-only records have no
/// sample indices. A bound after the last sample gives the insertion index at
/// the end. A sample beyond year 9999 lies after every representable bound.
pub fn TimeWindow::indices(
  self : TimeWindow,
  record : @mseed.Record,
) -> (Int32, Int32) raise WaveformError {
  match self.select_record(record) {
    HeaderPoint => (0, 0)
    Samples(first, end) => (first, end)
  }
}

///|
/// Test whether a parsed record has a selected sample or a selected
/// header-only timestamp. With both bounds omitted, accept every parsed
/// record, including opaque payloads with unspecified timing.
pub fn TimeWindow::contains_record(
  self : TimeWindow,
  record : @mseed.Record,
) -> Bool raise WaveformError {
  if self.from is None && self.until is None {
    return true
  }
  match self.select_record(record) {
    HeaderPoint => true
    Samples(first, end) => first < end
  }
}
