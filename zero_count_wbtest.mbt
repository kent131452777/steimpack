///|
test "a record with an unknown sample count keeps its raw payload accessible" {
  let zeroes = Bytes::makei(64, _ => 0)
  let record = @mseed.parse(@mseed.make_v3(test_header(), 11, 0, zeroes))
  assert_eq(record.payload, zeroes)
  assert_eq(
    waveform_error(record),
    Some(
      "cannot recover an integer waveform from a nonempty payload with unknown sample count",
    ),
  )
}

///|
test "a legacy record without a data section converts independently of its historical encoding" {
  let bytes : FixedArray[Byte] = FixedArray::make(256, 0)
  bytes.blit_from_bytesview(0, b"000001R TEST   BHZXX")
  bytes.unsafe_write_uint16_be(20, 2024)
  bytes.unsafe_write_uint16_be(22, 60)
  bytes[39] = 1
  bytes.unsafe_write_uint16_be(46, 48)
  bytes.unsafe_write_uint16_be(48, 1000)
  bytes[53] = 1
  bytes[54] = 8
  for encoding in [4, 5, 19, 100] {
    bytes[52] = encoding.to_byte()
    let source = @mseed.parse(Bytes::from_array(bytes))
    verify_samples(source)
    let decoded = samples(source)
    assert_true(decoded.is_empty())
    let (wire, n) = pack_record(
      source.header,
      @codec.Steim2,
      decoded,
      max_frames=1,
    )
    let converted = @mseed.parse(wire)
    assert_eq((n, converted.encoding, converted.sample_count), (0, 0, 0))
    assert_eq(converted.header.extra, source.header.extra)
  }
}
