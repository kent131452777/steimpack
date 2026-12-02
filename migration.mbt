///|
fn migration_payload(record : @mseed.Record) -> Bytes raise WaveformError {
  if record.sample_count == 0 {
    verify_samples(record)
    return b""
  }
  match record.encoding {
    10 | 11 => {
      guard record.version == 2 || !record.little_endian else {
        raise InvalidWaveform("miniSEED 3 Steim payloads must be big-endian")
      }
      let format = if record.encoding == 10 {
        @codec.Steim1
      } else {
        @codec.Steim2
      }
      @codec.to_big_endian(
        format,
        record.payload,
        record.sample_count,
        little_endian=record.little_endian,
      ) catch {
        e => raise InvalidWaveform(e.to_string())
      }
    }
    1 | 3 | 4 | 5 => {
      verify_samples(record)
      guard record.version == 2 || record.little_endian else {
        raise InvalidWaveform(
          "miniSEED 3 fixed-width samples must be little-endian",
        )
      }
      let width = match record.encoding {
        1 => 2
        5 => 8
        _ => 4
      }
      let length = record.sample_count * width
      if record.little_endian {
        record.payload[:length].to_owned()
      } else {
        // Flipping the low index bits reverses each 2-, 4- or 8-byte sample.
        Bytes::makei(length, i => record.payload[i ^ (width - 1)])
      }
    }
    code => raise InvalidWaveform("unsupported waveform encoding \{code}")
  }
}

///|
/// Write one parsed miniSEED 2 or 3 record as miniSEED 3, preserving its
/// numeric encoding, sample bits and translated header. Steim data is
/// checked through Xn in its original packing. A legacy header without data
/// is written with zero samples, encoding and rate.
pub fn migrate_record(record : @mseed.Record) -> Bytes raise WaveformError {
  guard record.version is (2 | 3) else {
    raise InvalidWaveform(
      "unsupported miniSEED format version \{record.version}",
    )
  }
  guard record.unmapped_blockettes.is_empty() else {
    let ids = record.unmapped_blockettes.map(id => id.to_string()).join(", ")
    raise InvalidWaveform("unmapped miniSEED 2 blockettes: \{ids}")
  }
  let payload = migration_payload(record)
  let (header, encoding) = if record.version == 2 && record.sample_count == 0 {
    ({ ..record.header, rate: 0.0, }, 0)
  } else {
    (record.header, record.encoding)
  }
  @mseed.make_v3(header, encoding, record.sample_count, payload) catch {
    e => raise InvalidWaveform(Show::to_string(e))
  }
}
