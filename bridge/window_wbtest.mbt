///|
test "the window bridge clips integer bytes and skips unrelated opaque payloads" {
  let header : @mseed.Header = {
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
  let from = "{\"year\":2024,\"day\":1,\"hour\":0,\"minute\":0,\"second\":1,\"nanosecond\":0}"
  let until = "{\"year\":2024,\"day\":1,\"hour\":0,\"minute\":0,\"second\":2,\"nanosecond\":0}"
  let window = create_window(from, until)
  let bytes = @mseed.make_v3(header, 1, 3, b"\x0a\x00\x14\x00\x1e\x00")
  assert_true(window_contains_record(window, bytes))
  assert_eq(window_samples(window, bytes), [20])
  let unknown = @mseed.make_v3(header, 100, 1, b"x")
  assert_false(window_contains_record(window, unknown))
  assert_true(window_samples(window, unknown).is_empty())
  assert_true(window_contains_record(create_window("", until), unknown))
  let empty = @mseed.make_v3({ ..header, second: 1, rate: 0.0, }, 0, 0, b"")
  assert_true(window_contains_record(create_window(from, ""), empty))
  assert_true(window_samples(window, empty).is_empty())
  let unknown_rate = @mseed.make_v3(
    { ..header, second: 1, rate: 0.0, },
    1,
    2,
    b"\x0b\x00\x16\x00",
  )
  assert_true(window_contains_record(window, unknown_rate))
  assert_eq(window_samples(create_window(from, ""), unknown_rate), [11, 22])
  let future = @mseed.make_v3(
    { ..header, year: 12000, rate: 0.0, },
    1,
    2,
    b"\x0b\x00\x16\x00",
  )
  assert_false(window_contains_record(window, future))
  assert_true(window_samples(window, future).is_empty())
}
