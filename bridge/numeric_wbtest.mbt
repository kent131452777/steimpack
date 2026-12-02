///|
fn numeric_header() -> @mseed.Header {
  {
    source_id: "FDSN:XX_TEST__B_H_Z",
    year: 2024,
    day: 1,
    hour: 0,
    minute: 0,
    second: 0,
    nanosecond: 0,
    rate: 1.0,
    flags: 0,
    publication: 1,
    extra: b"",
  }
}

///|
fn big_endian_double_record(payload : Bytes) -> Bytes {
  let data : FixedArray[Byte] = FixedArray::make(128, 0)
  data.blit_from_bytesview(0, b"000001R TEST   BHZXX")
  data.unsafe_write_uint16_be(20, 2024)
  data.unsafe_write_uint16_be(22, 1)
  data.unsafe_write_uint16_be(30, (payload.length() / 8).to_uint16())
  data.unsafe_write_uint16_be(32, 1)
  data.unsafe_write_uint16_be(34, 1)
  data[39] = 1
  data.unsafe_write_uint16_be(44, 64)
  data.unsafe_write_uint16_be(46, 48)
  data.unsafe_write_uint16_be(48, 1000)
  data[52] = 5
  data[53] = 1
  data[54] = 7
  data.blit_from_bytesview(64, payload)
  Bytes::from_array(data)
}

///|
test "Float64 export copies clipped signaling and quiet NaN bits and signed zero" {
  let header = numeric_header()
  let start = @wave.SampleTime::from_header(header)
  let middle = @wave.TimeWindow::new(from={ ..start, second: 1, }, until={
    ..start,
    second: 4,
  })
  let expected = b"\xbc\x9a\x78\x56\x34\x12\xf0\x7f\x42\x00\xfe\xdc\xba\x98\xfd\xff" +
    b"\x00\x00\x00\x00\x00\x00\x00\x80"
  let v3_payload = Bytes::make(8, 0) + expected + Bytes::make(8, 0)
  let big = Bytes::make(8, 0) +
    b"\x7f\xf0\x12\x34\x56\x78\x9a\xbc\xff\xfd\x98\xba\xdc\xfe\x00\x42" +
    b"\x80\x00\x00\x00\x00\x00\x00\x00" +
    Bytes::make(8, 0)
  assert_eq(
    float64_samples(middle, @mseed.make_v3(header, 5, 5, v3_payload)),
    expected,
  )
  assert_eq(float64_samples(middle, big_endian_double_record(big)), expected)
}

///|
test "Float64 export widens selected numbers and skips unrelated opaque payloads" {
  let header = numeric_header()
  let start = @wave.SampleTime::from_header(header)
  let from_second = @wave.TimeWindow::new(from={ ..start, second: 1, })
  let pcm = @mseed.make_v3(header, 1, 2, b"\xff\xff\x02\x00")
  let floats = @mseed.make_v3(header, 4, 2, b"\x00\x00\x40\x40\x00\x00\x00\x80")
  let nan = @mseed.make_v3(header, 4, 1, b"\x01\x00\x80\xff")
  assert_eq(
    float64_samples(from_second, pcm),
    b"\x00\x00\x00\x00\x00\x00\x00\x40",
  )
  assert_eq(
    float64_samples(from_second, floats),
    b"\x00\x00\x00\x00\x00\x00\x00\x80",
  )
  guard float64_samples(@wave.TimeWindow::new(), nan)[:] is [u64le(bits)] else {
    fail("expected a single double")
  }
  assert_true(bits.reinterpret_as_double().is_nan())
  assert_eq(
    float64_samples(from_second, @mseed.make_v3(header, 100, 1, b"x")),
    b"",
  )
  let empty = @mseed.make_v3({ ..header, rate: 0.0, }, 0, 0, b"")
  assert_eq(float64_samples(@wave.TimeWindow::new(), empty), b"")
}
