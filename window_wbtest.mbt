///|
fn window_start() -> SampleTime {
  { year: 2020, day: 60, hour: 1, minute: 2, second: 3, nanosecond: 0, }
}

///|
fn opaque_record(
  start : SampleTime,
  rate : Double,
  count : Int32,
) -> @mseed.Record raise {
  let header = {
    ..test_header(),
    year: start.year,
    day: start.day,
    hour: start.hour,
    minute: start.minute,
    second: start.second,
    nanosecond: start.nanosecond,
    rate,
  }
  @mseed.parse(@mseed.make_v3(header, 100, count, b"M"))
}

///|
test "half-open windows retain every sample sharing a rounded nanosecond" {
  let t = window_start()
  let t1 = { ..t, nanosecond: 1, }
  let t2 = { ..t, nanosecond: 2, }
  let rec = opaque_record(t, 2000000000.0, 8)
  let middle = TimeWindow::new(from=t1, until=t2)
  assert_eq(middle.indices(rec), (1, 3))
  assert_true(middle.contains_record(rec))
  assert_eq(TimeWindow::new(until=t1).indices(rec), (0, 1))
  assert_eq(TimeWindow::new(from=t2).indices(rec), (3, 8))
  assert_eq(TimeWindow::new().indices(rec), (0, 8))
  assert_false(TimeWindow::new(from=t1, until=t1).contains_record(rec))
}

///|
test "fractional hertz and negative periods use the stored binary rate and ties upward" {
  let t = window_start()
  let fractional = TimeWindow::new(from={ ..t, nanosecond: 24414062, }, until={
    ..t,
    nanosecond: 24414063,
  })
  assert_eq(fractional.indices(opaque_record(t, 40.96, 3)), (1, 2))
  let half = TimeWindow::new(from={ ..t, nanosecond: 976563, }, until={
    ..t,
    nanosecond: 976564,
  })
  assert_eq(half.indices(opaque_record(t, -0.0009765625, 3)), (1, 2))
  let gap = TimeWindow::new(from={ ..t, nanosecond: 1, }, until={
    ..t,
    nanosecond: 976563,
  })
  assert_false(gap.contains_record(opaque_record(t, -0.0009765625, 3)))
}

///|
test "leap second bounds apply to the individual record's UTC labels" {
  let leap : SampleTime = {
    year: 2016,
    day: 366,
    hour: 23,
    minute: 59,
    second: 60,
    nanosecond: 250000000,
  }
  let midnight : SampleTime = {
    year: 2017,
    day: 1,
    hour: 0,
    minute: 0,
    second: 0,
    nanosecond: 0,
  }
  let latter = TimeWindow::new(
    from={ ..leap, nanosecond: 500000000, },
    until=midnight,
  )
  assert_eq(latter.indices(opaque_record(leap, 4.0, 6)), (1, 3))
  let ordinary = opaque_record({ ..leap, second: 59, }, 4.0, 6)
  assert_eq(latter.indices(ordinary), (3, 3))
  assert_false(latter.contains_record(ordinary))
  assert_eq(TimeWindow::new(from=midnight).indices(ordinary), (3, 6))
}

///|
test "window endpoints are validated before observing any records" {
  let t = window_start()
  for
    invalid in [
      { ..t, year: 0, },
      { ..t, year: 10000, },
      { ..t, year: 1900, day: 366, },
      { ..t, day: 0, },
      { ..t, hour: 24, },
      { ..t, minute: 60, },
      { ..t, second: 61, },
      { ..t, nanosecond: -1, },
      { ..t, nanosecond: 1000000000, },
    ] {
    assert_true(
      (Some(TimeWindow::new(from=invalid)) catch { _ => None }) is None,
    )
    assert_true(
      (Some(TimeWindow::new(until=invalid)) catch { _ => None }) is None,
    )
  }
  assert_true(
    (Some(TimeWindow::new(from={ ..t, nanosecond: 1, }, until=t)) catch {
      _ => None
    })
    is None,
  )
}

///|
test "raw header-only, unknown-count, and unknown-rate selection use the available timing" {
  let t = window_start()
  let later = { ..t, second: 4, }
  let here = TimeWindow::new(from=t, until=later)
  let before = TimeWindow::new(until=t)
  let empty = @mseed.parse(
    @mseed.make_v3({ ..test_header(), nanosecond: 0, rate: 0.0, }, 0, 0, b""),
  )
  assert_true(here.contains_record(empty))
  assert_eq(here.indices(empty), (0, 0))
  assert_false(before.contains_record(empty))
  assert_false(TimeWindow::new(from=later).contains_record(empty))
  assert_true(here.contains_record({ ..empty, version: 2, encoding: 19, }))
  let single = opaque_record(t, 0.0, 1)
  assert_eq(here.indices(single), (0, 1))
  assert_eq(TimeWindow::new(from=later).indices(single), (1, 1))
  let unknown_count = opaque_record(t, 1.0, 0)
  assert_true(
    (Some(here.contains_record(unknown_count)) catch { _ => None }) is None,
  )
  for unknown in [unknown_count, opaque_record(t, 0.0, 2)] {
    assert_false(before.contains_record(unknown))
    assert_false(TimeWindow::new(from=t, until=t).contains_record(unknown))
    assert_true(TimeWindow::new().contains_record(unknown))
  }
}

///|
test "raw selection can use sample zero when the remaining times are unknown" {
  let t = { ..window_start(), second: 2, }
  let after = { ..t, second: 3, }
  let rec = opaque_record(t, 0.0, 2)
  let contains_start = TimeWindow::new(from=t, until=after)
  assert_true(contains_start.contains_record(rec))
  assert_true(TimeWindow::new(until=after).contains_record(rec))
  assert_eq(TimeWindow::new(from=t).indices(rec), (0, 2))
  assert_eq(TimeWindow::new(until=t).indices(rec), (0, 0))
  let excludes_start = TimeWindow::new(from=after)
  let raw_error = Ok(excludes_start.contains_record(rec)) catch { e => Err(e) }
  guard raw_error is Err(InvalidWaveform(raw_reason)) else {
    fail("expected a timing error")
  }
  assert_true(raw_reason.contains("sample rate"))
  let clipping_error = Ok(contains_start.indices(rec)) catch { e => Err(e) }
  guard clipping_error is Err(InvalidWaveform(clip_reason)) else {
    fail("expected unknown sample indices")
  }
  assert_true(clip_reason.contains("sample rate"))
}

///|
test "wide wire years use proven ordering before requiring timestamp arithmetic" {
  let t = window_start()
  let future = opaque_record({ ..t, year: 12000, }, 0.0, 2)
  let until = TimeWindow::new(until=t)
  let from = TimeWindow::new(from=t)
  assert_false(until.contains_record(future))
  assert_eq(until.indices(future), (0, 0))
  assert_true(from.contains_record(future))
  assert_eq(from.indices(future), (0, 2))
  assert_true(TimeWindow::new().contains_record(future))
  assert_eq(TimeWindow::new().indices(future), (0, 2))
  let early = opaque_record({ ..t, year: 0, }, -100000000000.0, 2)
  assert_true(until.contains_record(early))
  assert_true((Some(from.contains_record(early)) catch { _ => None }) is None)
  assert_true((Some(until.indices(early)) catch { _ => None }) is None)
  let single = { ..early, sample_count: 1, }
  assert_false(from.contains_record(single))
  assert_eq(from.indices(single), (1, 1))
  assert_eq(until.indices(single), (0, 1))
  let empty = @mseed.parse(
    @mseed.make_v3({ ..early.header, rate: 0.0, }, 0, 0, b""),
  )
  assert_false(from.contains_record(empty))
  assert_true(until.contains_record(empty))
}

///|
test "time indexing handles a full signed-header count and timestamps after year 9999" {
  let t = window_start()
  let late = TimeWindow::new(from={ ..t, second: 5, nanosecond: 100000000, }, until={
    ..t,
    second: 5,
    nanosecond: 100000001,
  })
  assert_eq(
    late.indices(opaque_record(t, 1000000000.0, 2147483647)),
    (2100000000, 2100000001),
  )
  let edge : SampleTime = {
    year: 9999,
    day: 365,
    hour: 23,
    minute: 59,
    second: 59,
    nanosecond: 999999998,
  }
  let last = { ..edge, nanosecond: 999999999, }
  for rate in [1000000000.0, 1UL.reinterpret_as_double()] {
    let rec = opaque_record(edge, rate, 10)
    assert_eq(TimeWindow::new(until=last).indices(rec), (0, 1))
    assert_eq(TimeWindow::new(from=last).indices(rec), (1, 10))
  }
}

///|
test "clipped PCM validates the complete extent and respects both byte orders" {
  let v3 = @mseed.parse(
    @mseed.make_v3(test_header(), 1, 3, b"\xff\x7f\x00\x80\xff\xff"),
  )
  assert_eq(samples_range(v3, 1, 3), [-32768, -1])
  let v2 = {
    ..v3,
    version: 2,
    little_endian: false,
    payload: b"\x7f\xff\x80\x00\xff\xff\xee",
  }
  assert_eq(samples_range(v2, 1, 2), [-32768])
  let wide = {
    ..v2,
    encoding: 3,
    sample_count: 2,
    payload: b"\x11\x22\x33\x44\x80\x00\x00\x01",
  }
  assert_eq(samples_range(wide, 1, 2), [-2147483647])
  let little = {
    ..wide,
    little_endian: true,
    payload: b"\x44\x33\x22\x11\x01\x00\x00\x80",
  }
  assert_eq(samples_range(little, 1, 2), [-2147483647])
  assert_true(
    (Some(samples_range({ ..v3, sample_count: 4, }, 0, 1)) catch { _ => None })
    is None,
  )
  assert_true(
    (Some(samples_range({ ..v3, sample_count: 2, }, 0, 1)) catch { _ => None })
    is None,
  )
  for range in [(-1, 0), (2, 1), (2, 4)] {
    let (start, end) = range
    assert_true(
      (Some(samples_range(v3, start, end)) catch { _ => None }) is None,
    )
  }
  assert_eq(samples_range(v3, 3, 3), [])
}

///|
test "full-record decoding retains the Steim count diagnostic for an invalid constructed record" {
  let base = opaque_record(window_start(), 20.0, 1)
  for encoding in [10, 11] {
    let invalid = { ..base, encoding, sample_count: -1, }
    assert_eq(
      waveform_error(invalid),
      Some("sample count -1 exceeds the frame capacity or supported range"),
    )
  }
}
