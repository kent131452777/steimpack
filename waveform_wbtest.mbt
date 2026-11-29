///|
fn test_header() -> @mseed.Header {
  {
    source_id: "FDSN:XX_TEST__B_H_Z",
    year: 2020,
    day: 60,
    hour: 1,
    minute: 2,
    second: 3,
    nanosecond: 7,
    rate: 20.0,
    flags: 0,
    publication: 1,
    extra: b"",
  }
}

///|
test "read signed miniSEED 3 PCM and keep the original start on offset zero" {
  let header = test_header()
  let values = @mseed.parse(
    @mseed.make_v3(header, 1, 3, b"\x00\x80\xff\xff\xff\x7f"),
  )
  verify_samples(values)
  assert_eq(samples(values), [-32768, -1, 32767])
  let wide = @mseed.parse(@mseed.make_v3(header, 3, 1, b"\x00\x00\x00\x80"))
  verify_samples(wide)
  assert_eq(samples(wide), [-2147483648])
  assert_eq(advance_header(header, 0L).nanosecond, 7)
  assert_eq(advance_header(header, 1L).nanosecond, 50000007)
}

///|
fn waveform_error(record : @mseed.Record) -> String? raise {
  let decoded = try {
    ignore(samples(record))
    None
  } catch {
    InvalidWaveform(message) => Some(message)
  }
  let verified = try {
    verify_samples(record)
    None
  } catch {
    InvalidWaveform(message) => Some(message)
  }
  assert_eq(verified, decoded)
  verified
}

///|
test "PCM validation checks sample extents and accepts legacy padding" {
  let short = @mseed.parse(
    @mseed.make_v3(test_header(), 3, 2, b"\xff\x00\x00\x00"),
  )
  let bad_length = Some(
    "integer payload length disagrees with the declared sample count",
  )
  assert_eq(waveform_error(short), bad_length)
  let padded = { ..short, encoding: 1, payload: b"\x80\x00\x7f\xff\xaa", }
  assert_eq(waveform_error(padded), bad_length)
  assert_eq(waveform_error({ ..short, sample_count: 2147483647, }), bad_length)
  let legacy = { ..padded, version: 2, little_endian: false, }
  verify_samples(legacy)
  assert_eq(samples(legacy), [-32768, 32767])
}

///|
test "opaque data and header-only records follow the waveform rules" {
  let custom = @mseed.parse(@mseed.make_v3(test_header(), 100, 1, b"M"))
  assert_eq(waveform_error(custom), Some("unsupported waveform encoding 100"))
  let empty = @mseed.parse(
    @mseed.make_v3({ ..test_header(), rate: 0.0, }, 0, 0, b""),
  )
  verify_samples(empty)
  assert_eq(samples(empty), [])
  assert_eq(
    waveform_error({ ..empty, encoding: 11, }),
    Some("a header-only miniSEED 3 record must use encoding 0"),
  )
  for version in [2, 3] {
    assert_eq(
      waveform_error({ ..custom, version, sample_count: 0, }),
      Some(
        "cannot recover an integer waveform from a nonempty payload with unknown sample count",
      ),
    )
  }
}

///|
test "record verification checks Steim integration with the declared byte order" {
  let prefix = b"\x00\x00\x00\x01\x05\x00\x00\x00\x0b\x00\x00\x00\x00\x01\x02\x03"
  let payload = prefix + Bytes::make(48, 0)
  let base = @mseed.parse(@mseed.make_v3(test_header(), 11, 4, payload))
  for encoding in [10, 11] {
    let legacy = { ..base, version: 2, encoding, little_endian: true, }
    verify_samples(legacy)
    assert_eq(samples(legacy), [5, 6, 8, 11])
    let bad_xn = Bytes::makei(64, i => if i == 8 { 19 } else { payload[i] })
    assert_eq(
      waveform_error({ ..legacy, payload: bad_xn, }),
      Some(
        "reverse integration constant Xn is 19 and the last decoded sample is 11",
      ),
    )
  }
}
