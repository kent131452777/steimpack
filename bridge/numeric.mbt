///|
#export_name("float64Samples")
pub fn float64_samples(window : @wave.TimeWindow, data : Bytes) -> Bytes {
  let record = @mseed.parse(data) catch { e => fail(Show::to_string(e)) }
  let (first, end) = window.indices(record) catch {
    e => fail(Show::to_string(e))
  }
  if first == end {
    return b""
  }
  if record.encoding == 5 {
    @wave.verify_samples(record) catch {
      e => fail(Show::to_string(e))
    }
    // Copy raw IEEE words to preserve NaN payloads, including signaling NaNs.
    let bytes = record.payload[first * 8:end * 8]
    if record.little_endian {
      return bytes.to_owned()
    }
    // Flip the low three index bits to reverse each eight-byte word.
    return Bytes::makei(bytes.length(), i => bytes[i ^ 7])
  }
  let values = @wave.samples_f64_range(record, first, end) catch {
    e => fail(Show::to_string(e))
  }
  let out : FixedArray[Byte] = FixedArray::make(values.length() * 8, 0)
  for i, value in values {
    out.unsafe_write_uint64_le(i * 8, value.reinterpret_as_uint64())
  }
  Bytes::from_array(out)
}
