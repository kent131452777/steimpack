///|
priv struct RecordInterval {
  start : Stamp
  finish : Stamp
}

///|
/// Return false for a genuine empty header. Each other record must have a
/// positive count and finite, nonzero sample rate to establish its duration.
fn has_sample_timing(record : @mseed.Record) -> Bool raise @wave.WaveformError {
  let header = record.header
  if record.sample_count == 0 &&
    record.payload.is_empty() &&
    (record.version == 2 || (record.encoding == 0 && header.rate == 0.0)) {
    return false
  }
  guard record.sample_count > 0 else {
    raise @wave.InvalidWaveform("sample count is unknown")
  }
  guard header.rate != 0.0 && header.rate.is_finite() else {
    raise @wave.InvalidWaveform("sample rate is zero or nonfinite")
  }
  true
}

///|
fn record_interval(
  record : @mseed.Record,
) -> RecordInterval? raise @wave.WaveformError {
  guard has_sample_timing(record) else { return None }
  let header = record.header
  let time = @wave.SampleTime::from_header(header)
  let end = @wave.time_at(time, header.rate, record.sample_count.to_int64())
  Some({ start: stamp(time), finish: stamp(end), })
}

///|
/// Both ends gain only the leaps preceding the start, preserving physical
/// duration. time_at has already rolled a starting :60 forward into :00.
fn RecordInterval::end_ns(
  self : RecordInterval,
  prior_leaps : Int64,
) -> @bigint.BigInt {
  let start_leap = if self.start.second == 60 &&
    self.finish.minute > self.start.minute {
    1L
  } else {
    0L
  }
  instant_ns(self.finish, prior_leaps + start_leap)
}
