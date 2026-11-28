///|
fn[T] record_error(f : () -> T raise @mseed.RecordError) -> @mseed.RecordError? {
  try {
    ignore(f())
    None
  } catch {
    e => Some(e)
  }
}

///|
fn fixture_header() -> @mseed.Header {
  {
    source_id: "FDSN:XX_TEST__L_H_Z",
    year: 2024,
    day: 366,
    hour: 23,
    minute: 59,
    second: 60,
    nanosecond: 123456789,
    rate: -2.5,
    flags: 7,
    publication: 9,
    extra: b"{\"x\":1}",
  }
}

///|
// An independently packed record with CRC-32C 0x6d569cf6.
fn v3_fixture() -> Bytes raise {
  @hex.decode(
    "4d53030715cd5b07e8076e01173b3c0100000000000004c002000000f69c566d" +
    "09130700040000004644534e3a58585f544553545f5f4c5f485f5a7b2278223a317d0100feff",
  )
}

///|
test "streaming length from the fixed header of FDSN reference-sinusoid-steim1" {
  let fixed = @hex.decode(
    "4d53030415cd5b07e6079c001420260a000000000000f03ff4010000605ab8ef0113000000060000",
  )
  for n in 0..<40 {
    @test.assert_eq(@mseed.record_length(fixed[:n].to_owned()), None)
  }
  @test.assert_eq(@mseed.record_length(fixed), Some(1595))
  assert_true(record_error(() => @mseed.record_length(b"MX")) is Some(_))
  assert_true(record_error(() => @mseed.record_length(b"MS\x02")) is Some(_))
}

///|
test "parse and regenerate an independently checksummed miniSEED 3 record" {
  let bytes = v3_fixture()
  let rec = @mseed.parse(bytes)
  @test.assert_eq(rec.header, fixture_header())
  @test.assert_eq(rec.version, 3)
  @test.assert_eq(rec.encoding, 1)
  @test.assert_eq(rec.sample_count, 2)
  @test.assert_eq(rec.byte_length, 70)
  assert_true(rec.little_endian)
  @test.assert_eq(rec.payload, b"\x01\x00\xfe\xff")
  @test.assert_eq(@mseed.make_v3(rec.header, 1, 2, rec.payload), bytes)
}

///|
test "CRC covers the header, source, extras and last payload byte" {
  let bytes = v3_fixture()
  for index in [3, 28, 41, 62, bytes.length() - 1] {
    let changed = bytes.to_fixedarray()
    changed[index] = (changed[index].to_int() ^ 1).to_byte()
    assert_true(
      record_error(() => @mseed.parse(Bytes::from_array(changed)))
      is Some(@mseed.BadChecksum(_, _)),
    )
  }
  assert_true(
    record_error(() => @mseed.parse(bytes[:69].to_owned()))
    is Some(@mseed.BadLength(_)),
  )
  assert_true(
    record_error(() => @mseed.parse(bytes + b"!")) is Some(@mseed.BadLength(_)),
  )
}

///|
test "reject impossible dates, field sizes and malformed extra headers" {
  let h = fixture_header()
  for
    invalid in [
      { ..h, year: 2023, },
      { ..h, nanosecond: 1000000000, },
      { ..h, day: 0, },
      { ..h, hour: 24, },
      { ..h, minute: 60, },
      { ..h, second: 61, },
      { ..h, source_id: "", },
      { ..h, source_id: "XX\u{2603}", },
      { ..h, source_id: String::make(256, 'A'), },
      { ..h, publication: 256, },
      { ..h, flags: -1, },
      { ..h, rate: 0.0 / 0.0, },
      { ..h, extra: b"oops", },
      { ..h, extra: b"[]", },
      { ..h, extra: b"{\"x\":\"\xff\"}", },
    ] {
    assert_true(
      record_error(() => @mseed.make_v3(invalid, 1, 2, b"1234")) is Some(_),
    )
  }
  assert_true(record_error(() => @mseed.make_v3(h, 256, 2, b"1234")) is Some(_))
  assert_true(record_error(() => @mseed.make_v3(h, 1, -1, b"1234")) is Some(_))
  let huge = v3_fixture().to_fixedarray()
  huge[39] = 128
  assert_true(
    record_error(() => @mseed.record_length(Bytes::from_array(huge)))
    is Some(@mseed.BadLength(_)),
  )
  huge[39] = 0
  huge[27] = 128
  assert_true(
    record_error(() => @mseed.parse(Bytes::from_array(huge))) is Some(_),
  )
}

///|
test "header-only records and opaque payloads with unknown sample counts" {
  let header = { ..fixture_header(), rate: 0.0, }
  let empty = @mseed.parse(@mseed.make_v3(header, 0, 0, b""))
  @test.assert_eq(empty.header, header)
  @test.assert_eq(empty.payload, b"")
  let unknown = @mseed.parse(@mseed.make_v3(header, 100, 0, b"\x00\x01\x02"))
  @test.assert_eq(unknown.sample_count, 0)
  @test.assert_eq(unknown.payload, b"\x00\x01\x02")
  assert_true(record_error(() => @mseed.make_v3(header, 10, 0, b"")) is Some(_))
  assert_true(record_error(() => @mseed.make_v3(header, 0, 1, b"")) is Some(_))
  assert_true(
    record_error(() => @mseed.make_v3(fixture_header(), 0, 0, b"")) is Some(_),
  )
}
