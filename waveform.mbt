///|
/// Compute a new record start from the original stream header, keeping its metadata.
pub fn advance_header(
  header : @mseed.Header,
  offset : Int64,
) -> @mseed.Header raise WaveformError {
  if offset == 0L {
    return header
  }
  let t = time_at(
    {
      year: header.year,
      day: header.day,
      hour: header.hour,
      minute: header.minute,
      second: header.second,
      nanosecond: header.nanosecond,
    },
    header.rate,
    offset,
  )
  {
    ..header,
    year: t.year,
    day: t.day,
    hour: t.hour,
    minute: t.minute,
    second: t.second,
    nanosecond: t.nanosecond,
  }
}

///|
fn pcm(
  data : Bytes,
  count : Int32,
  size : Int32,
  little : Bool,
  version : Int32,
) -> Array[Int32] raise WaveformError {
  guard count >= 0 &&
    count <= data.length() / size &&
    (version == 2 || count * size == data.length()) else {
    raise InvalidWaveform(
      "integer payload length disagrees with the declared sample count",
    )
  }
  Array::makei(count, fn(i) {
    let pos = i * size
    let mut word = 0
    for j in 0..<size {
      let index = if little { pos + size - 1 - j } else { pos + j }
      word = (word << 8) | data[index].to_int()
    }
    if size == 2 {
      word << 16 >> 16
    } else {
      word
    }
  })
}

///|
/// Decode one integer waveform record. Both byte orders are accepted for legacy
/// input. Header-only records yield an empty series.
pub fn samples(record : @mseed.Record) -> Array[Int32] raise WaveformError {
  if record.sample_count == 0 {
    guard record.payload.is_empty() else {
      raise InvalidWaveform(
        "cannot recover an integer waveform from a nonempty payload with unknown sample count",
      )
    }
    guard record.version == 2 || record.encoding == 0 else {
      raise InvalidWaveform(
        "a header-only miniSEED 3 record must use encoding 0",
      )
    }
    return []
  }
  match record.encoding {
    1 =>
      pcm(
        record.payload,
        record.sample_count,
        2,
        record.little_endian,
        record.version,
      )
    3 =>
      pcm(
        record.payload,
        record.sample_count,
        4,
        record.little_endian,
        record.version,
      )
    10 | 11 => {
      let format = if record.encoding == 10 {
        @codec.Steim1
      } else {
        @codec.Steim2
      }
      @codec.decode(
        format,
        record.payload,
        record.sample_count,
        little_endian=record.little_endian,
      ) catch {
        e => raise InvalidWaveform(e.to_string())
      }
    }
    code => raise InvalidWaveform("unsupported waveform encoding \{code}")
  }
}
