///|
test "large jumps split before an unrepresentable Steim-2 difference" {
  let series = [17, 16, 0, 700000000, 700000003]
  let header = test_header()
  let (first, count) = pack_record(header, @codec.Steim2, series, max_frames=1)
  assert_eq(count, 3)
  assert_eq(samples(@mseed.parse(first)), [17, 16, 0])
  let (second, rest) = pack_record(
    advance_header(header, count.to_int64()),
    @codec.Steim2,
    series[count:],
    max_frames=1,
  )
  assert_eq(rest, 2)
  let record = @mseed.parse(second)
  assert_eq(record.header.nanosecond, 150000007)
  assert_eq(samples(record), [700000000, 700000003])
}

///|
test "pack a header-only record and preserve its extra headers" {
  let header = { ..test_header(), extra: b"{\"example\":1}", }
  let (record, count) = pack_record(header, @codec.Steim1, [], max_frames=1)
  assert_eq(count, 0)
  let parsed = @mseed.parse(record)
  assert_eq(parsed.header.rate, 0.0)
  assert_eq(parsed.header.extra, header.extra)
  assert_eq(samples(parsed), [])
}
