///|
// Three blockettes, a big-endian header, little-endian int16 payload and
// nonzero padding. The fixed-header fraction is 9999, the correction +2
// (100-microsecond units), and blockette 1001 supplies -25 microseconds.
fn legacy_fixture() -> Bytes raise {
  @hex.decode(
    "30303030303751205445535420202042485a585807e8016e173b3b00270f0002" +
    "fffe00030528820300000002005000300064003c414800000000000003e90044" +
    "57e7000003e8000001000800000000000100feff",
  ) +
  Bytes::make(172, 0xa5)
}

///|
fn with_byte(data : Bytes, index : Int32, value : Byte) -> Bytes {
  let arr = data.to_fixedarray()
  arr[index] = value
  Bytes::from_array(arr)
}

///|
test "find blockette 1000 after rate and timing blockettes in a partial record" {
  let bytes = legacy_fixture()
  for n in 0..<75 {
    @test.assert_eq(@mseed.record_length(bytes[:n].to_owned()), None)
  }
  @test.assert_eq(@mseed.record_length(bytes[:75].to_owned()), Some(256))
  @test.assert_eq(@mseed.record_length(bytes + bytes), Some(256))
  assert_true(
    record_error(() => @mseed.parse(bytes + bytes)) is Some(@mseed.BadLength(_)),
  )
}

///|
test "frame and read 128-byte miniSEED 2 archive records" {
  let bytes = with_byte(legacy_fixture()[:128].to_owned(), 74, 7)
  @test.assert_eq(@mseed.record_length(bytes[:75].to_owned()), Some(128))
  let r = @mseed.parse(bytes)
  @test.assert_eq(
    (r.byte_length, r.sample_count, r.payload),
    (128, 2, b"\x01\x00\xfe\xff"),
  )
  assert_true(
    record_error(() => @mseed.record_length(with_byte(bytes, 74, 6)))
    is Some(@mseed.BadLength(_)),
  )
}

///|
test "apply SEED clock corrections across New Year, with distinct header and payload order" {
  let bytes = legacy_fixture()
  let r = @mseed.parse(bytes)
  @test.assert_eq(r.version, 2)
  @test.assert_eq(r.encoding, 1)
  @test.assert_eq(r.sample_count, 2)
  @test.assert_eq(r.byte_length, 256)
  assert_true(r.little_endian)
  @test.assert_eq(r.payload, b"\x01\x00\xfe\xff")
  @test.assert_eq(r.header.source_id, "FDSN:XX_TEST__B_H_Z")
  @test.assert_eq((r.header.year, r.header.day), (2025, 1))
  @test.assert_eq(
    (r.header.hour, r.header.minute, r.header.second, r.header.nanosecond),
    (0, 0, 0, 75000),
  )
  @test.assert_eq(r.header.rate, 12.5)
  @test.assert_eq((r.header.publication, r.header.flags), (3, 7))
  let extras = @json.parse(@utf8.decode(r.header.extra))
  let wanted = @json.parse(
    "{\"FDSN\":{\"Sequence\":7,\"DataQuality\":\"Q\",\"Time\":{\"Quality\":87,\"Correction\":0.0002}," +
    "\"Event\":{\"Begin\":true},\"Flags\":{\"StartOfTimeSeries\":true,\"DigitizerClipping\":true}}}",
  )
  @test.assert_eq(extras, wanted)
  let already_applied = @mseed.parse(with_byte(bytes, 36, 7)).header
  @test.assert_eq(
    (
      already_applied.year,
      already_applied.day,
      already_applied.second,
      already_applied.nanosecond,
    ),
    (2024, 366, 59, 999875000),
  )
}

///|
test "IRIS ANMO fixed header uses blockette 1001 microseconds and quality flags" {
  let prefix = @hex.decode(
    "3030303030304d20414e4d4f20303042485a495507da003a061e000000c301a3" +
    "0014000100200002000000000040003003e800380b01090003e9000064260000",
  )
  @test.assert_eq(@mseed.record_length(prefix[:55].to_owned()), Some(512))
  let r = @mseed.parse(prefix + Bytes::make(448, 0))
  @test.assert_eq(
    (r.header.year, r.header.day, r.header.nanosecond),
    (2010, 58, 19538000),
  )
  @test.assert_eq(
    (r.header.source_id, r.header.rate, r.header.publication),
    ("FDSN:IU_ANMO_00_B_H_Z", 20.0, 4),
  )
  @test.assert_eq(
    (r.encoding, r.sample_count, r.little_endian),
    (11, 419, false),
  )
  @test.assert_eq(r.payload.length(), 448)
}

///|
test "little-endian libmseed reference header and signed SEED sample-rate factors" {
  let prefix = @hex.decode(
    "30303030303152205445535420202042485a5858dc078500000000000000f700" +
    "28000100000000010000000040003000e80300000b0009000000000000000000",
  )
  let bytes = prefix + Bytes::make(448, 0)
  let r = @mseed.parse(bytes)
  @test.assert_eq(
    (r.header.year, r.header.day, r.header.rate),
    (2012, 133, 40.0),
  )
  @test.assert_eq(
    (r.encoding, r.sample_count, r.little_endian),
    (11, 247, true),
  )
  @test.assert_eq((r.header.flags, r.header.publication), (0, 1))
  for
    pair in [
      (2, 3, 6.0),
      (3, -2, 1.5),
      (-2, 3, 1.5),
      (-2, -3, -6.0),
      (0, 5, 0.0),
    ] {
    let changed = bytes.to_fixedarray()
    changed.unsafe_write_uint16_le(32, pair.0.to_uint16())
    changed.unsafe_write_uint16_le(34, pair.1.to_uint16())
    @test.assert_eq(
      @mseed.parse(Bytes::from_array(changed)).header.rate,
      pair.2,
    )
  }
}

///|
test "reject broken blockette chains and impossible sample or frame extents" {
  let bytes = legacy_fixture()
  for
    bad in [
      with_byte(bytes, 39, 4), // count claims one too many
      with_byte(bytes, 51, 48), // cycle
      with_byte(bytes, 51, 54), // points into blockette 100
      with_byte(bytes, 47, 40), // first blockette in fixed header
      with_byte(bytes, 45, 70), // data overlaps blockette 1000
      with_byte(bytes, 69, 233), // second 1001, no 1000
      with_byte(bytes, 73, 2), // neither byte order
      with_byte(bytes, 74, 31), // dangerous shift
      with_byte(bytes, 74, 6), // below the smallest supported physical record
      with_byte(bytes, 30, 1), // too many int16 samples for data section
      with_byte(with_byte(bytes, 72, 10), 67, 12), // too many 64-byte frames
    ] {
    assert_true(record_error(() => @mseed.parse(bad)) is Some(_))
  }
  let one_frame = @mseed.parse(with_byte(with_byte(bytes, 72, 10), 67, 1))
  @test.assert_eq(one_frame.payload.length(), 64)
}

///|
test "negative microseconds borrow across leap year and preserve a labeled leap second" {
  let bytes = legacy_fixture().to_fixedarray()
  bytes.unsafe_write_uint16_be(20, 2025)
  bytes.unsafe_write_uint16_be(22, 1)
  for i in 24..<30 {
    bytes[i] = 0
  }
  bytes[36] = 2
  let h = @mseed.parse(Bytes::from_array(bytes)).header
  @test.assert_eq(
    (h.year, h.day, h.hour, h.minute, h.second, h.nanosecond),
    (2024, 366, 23, 59, 59, 999975000),
  )
  bytes[26] = 60
  bytes[65] = 25
  let leap = @mseed.parse(Bytes::from_array(bytes)).header
  @test.assert_eq((leap.minute, leap.second, leap.nanosecond), (0, 60, 25000))
}

///|
test "report unknown blockette identifiers while retaining the waveform" {
  let bytes = legacy_fixture()
  let r = @mseed.parse(with_byte(with_byte(bytes, 48, 3), 49, 133))
  @test.assert_eq(r.unmapped_blockettes, [901])
  @test.assert_eq(r.header.rate, 1.5)
  @test.assert_eq(r.payload, b"\x01\x00\xfe\xff")
  @test.assert_eq(@mseed.parse(v3_fixture()).unmapped_blockettes, [])
}

///|
test "blockette evidence resolves historic years whose byte swap looks contemporary" {
  let bytes = legacy_fixture().to_fixedarray()
  // 1800 swaps to 2055. Day 1 swaps to 256. Both are plausible dates.
  bytes.unsafe_write_uint16_be(20, 1800)
  bytes.unsafe_write_uint16_be(22, 1)
  bytes.unsafe_write_uint16_be(28, 0)
  @test.assert_eq(
    @mseed.record_length(Bytes::from_array(bytes[:75])),
    Some(256),
  )
  @test.assert_eq(@mseed.parse(Bytes::from_array(bytes)).header.year, 1800)
}

///|
test "unknown legacy sample counts preserve the whole declared data section" {
  let zero_count = with_byte(legacy_fixture(), 31, 0)
  for code in [0, 1, 2, 3, 4, 5, 10, 11, 19, 100] {
    let bytes = with_byte(zero_count, 72, code.to_byte())
    let record = @mseed.parse(bytes)
    @test.assert_eq(record.sample_count, 0)
    @test.assert_eq(record.payload, bytes[80:].to_owned())
    let header_only = @mseed.parse(with_byte(bytes, 45, 0))
    @test.assert_eq(header_only.payload, b"")
  }
}

///|
test "fragmented historic record waits for the later of two plausible blockette offsets" {
  let bytes : FixedArray[Byte] = FixedArray::make(2048, 0)
  bytes.blit_from_bytesview(0, legacy_fixture()[:48])
  bytes.unsafe_write_uint16_be(20, 1800)
  bytes.unsafe_write_uint16_be(22, 1)
  bytes.unsafe_write_uint16_be(28, 0)
  bytes.unsafe_write_uint16_be(30, 1)
  bytes[39] = 1
  bytes.unsafe_write_uint16_be(44, 832)
  bytes.unsafe_write_uint16_be(46, 770)
  bytes.blit_from_bytesview(770, b"\x03\xe8\x00\x00\x03\x01\x0b\x00")
  bytes.blit_from_bytesview(832, b"\xff\xff\xff\x85")
  let record = Bytes::from_array(bytes)
  // The other interpretation reads year 2055 and looks at offset 515,
  // where four zero padding bytes resemble an invalid blockette.
  for count in [48, 518, 519, 769, 773, 776] {
    @test.assert_eq(@mseed.record_length(record[:count].to_owned()), None)
  }
  @test.assert_eq(@mseed.record_length(record[:777].to_owned()), Some(2048))
  let parsed = @mseed.parse(record)
  @test.assert_eq(
    (parsed.header.year, parsed.payload),
    (1800, b"\xff\xff\xff\x85"),
  )
  // A complete input with an invalid chain still reports a header error.
  let malformed = with_byte(record, 771, 0)
  assert_true(
    record_error(() => @mseed.parse(malformed)) is Some(@mseed.BadHeader(_)),
  )
}

///|
test "a positive compressed frame count requires a legacy data section" {
  let header_only = with_byte(with_byte(legacy_fixture(), 31, 0), 45, 0)
  for encoding in [10, 11, 19] {
    let no_section = with_byte(header_only, 72, encoding.to_byte())
    @test.assert_eq(@mseed.parse(no_section).payload, b"")
    let contradicts = with_byte(no_section, 67, 1)
    assert_true(
      record_error(() => @mseed.parse(contradicts)) is Some(@mseed.BadLength(_)),
    )
  }
}
