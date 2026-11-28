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
  assert_eq(samples(values), [-32768, -1, 32767])
  let wide = @mseed.parse(@mseed.make_v3(header, 3, 1, b"\x00\x00\x00\x80"))
  assert_eq(samples(wide), [-2147483648])
  assert_eq(advance_header(header, 0L).nanosecond, 7)
  assert_eq(advance_header(header, 1L).nanosecond, 50000007)
}

///|
test "sample extraction rejects unsupported and truncated integer payloads" {
  let header = test_header()
  let short = @mseed.parse(@mseed.make_v3(header, 3, 2, b"\xff\x00\x00\x00"))
  let rejected = try {
    ignore(samples(short))
    false
  } catch {
    _ => true
  }
  assert_true(rejected)
  let custom = @mseed.parse(@mseed.make_v3(header, 100, 0, b"M"))
  let rejected = try {
    ignore(samples(custom))
    false
  } catch {
    _ => true
  }
  assert_true(rejected)
}
