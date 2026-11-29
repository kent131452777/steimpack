///|
fn record(
  id : String,
  second : Int32,
  count : Int32,
  rate~ : Double = 2.0,
  ns~ : Int32 = 0,
  year~ : Int32 = 2024,
  day~ : Int32 = 1,
  hour~ : Int32 = 0,
  minute~ : Int32 = 0,
) -> @mseed.Record {
  {
    header: {
      source_id: id,
      year,
      day,
      hour,
      minute,
      second,
      nanosecond: ns,
      rate,
      flags: 0,
      publication: 1,
      extra: b"",
    },
    version: 3,
    encoding: 100,
    sample_count: count,
    little_endian: true,
    payload: b"x",
    byte_length: 1,
    unmapped_blockettes: [],
  }
}

///|
test "interleaved sources keep separate exclusive ends and one-sample gaps" {
  let tracker = Tracker::new()
  assert_eq(tracker.step(record("A", 0, 4, ns=123)), [])
  assert_eq(tracker.step(record("B", 7, 2)), [])
  assert_eq(tracker.step(record("A", 2, 1, ns=500000123)), [
    Gap("A", 500000000N),
  ])
  assert_eq(tracker.step(record("B", 8, 1)), [])
  assert_eq(tracker.step(record("A", 3, 1, ns=123)), [])
}

///|
test "duplicates and contained out-of-order records preserve the longest coverage" {
  let tracker = Tracker::new()
  let first = record("A", 0, 10, rate=1.0)
  assert_eq(tracker.step(first), [])
  assert_eq(tracker.step(first), [Overlap("A", -10000000000N)])
  assert_eq(tracker.step(record("A", 2, 1, rate=1.0)), [
    Overlap("A", -8000000000N),
  ])
  assert_eq(tracker.step(record("A", 9, 4, rate=1.0)), [
    Overlap("A", -1000000000N),
  ])
  assert_eq(tracker.step(record("A", 13, 1, rate=1.0)), [])
}

///|
test "tolerance includes both signs at the exact nanosecond boundary" {
  let tracker = Tracker::new(tolerance_ns=3UL)
  assert_eq(tracker.step(record("A", 1, 1, rate=1.0)), [])
  assert_eq(tracker.step(record("A", 2, 1, rate=1.0, ns=3)), [])
  assert_eq(tracker.step(record("A", 3, 1, rate=1.0)), [])
  assert_eq(tracker.step(record("A", 4, 1, rate=1.0, ns=4)), [Gap("A", 4N)])
  assert_eq(tracker.step(record("A", 5, 1, rate=1.0)), [Overlap("A", -4N)])
}

///|
test "rate changes use input order and equivalent hertz and period encodings" {
  let tracker = Tracker::new()
  assert_eq(tracker.step(record("A", 0, 20, rate=20.0)), [])
  assert_eq(tracker.step(record("A", 1, 20, rate=-0.05)), [])
  assert_eq(tracker.step(record("A", 3, 1, rate=1.0)), [
    Gap("A", 1000000000N),
    RateChange("A", previous_rate=-0.05, sample_rate=1.0),
  ])
  assert_eq(tracker.step(record("A", 0, 1, rate=2.0)), [
    Overlap("A", -4000000000N),
    RateChange("A", previous_rate=1.0, sample_rate=2.0),
  ])
  assert_eq(tracker.step(record("A", 4, 1, rate=1.0)), [
    RateChange("A", previous_rate=2.0, sample_rate=1.0),
  ])
}

///|
test "header-only records skip and unassessed data clears just its own baseline" {
  let tracker = Tracker::new()
  let a = record("A", 0, 1)
  let b = record("B", 0, 1)
  assert_eq(tracker.step(a), [])
  assert_eq(tracker.step(b), [])
  let empty = { ..record("A", 0, 0, rate=0.0), payload: b"", encoding: 0, }
  assert_eq(tracker.step(empty), [])
  assert_eq(tracker.step({ ..empty, version: 2, encoding: 19, }), [])
  assert_eq(tracker.step(record("A", 1, 1)), [Gap("A", 500000000N)])
  for
    unknown in [
      record("A", 0, 0),
      record("A", 0, 2, rate=0.0),
      record("A", 59, 2, rate=-86400.0, year=9999, day=365),
      record("A", 0, 1, year=0),
      record("A", 0, 1, year=10000),
    ] {
    assert_true(tracker.step(unknown) is [Unassessed("A", _)])
    assert_eq(tracker.step(a), [])
  }
  assert_eq(tracker.step(record("B", 1, 1)), [Gap("B", 500000000N)])
}

///|
test "fractional intervals round at nanosecond precision across the pre-1970 midnight" {
  let tracker = Tracker::new()
  let first = record(
    "A",
    59,
    2,
    rate=3.0,
    ns=900000005,
    year=1968,
    day=366,
    hour=23,
    minute=59,
  )
  assert_eq(tracker.step(first), [])
  assert_eq(
    tracker.step(record("A", 0, 3, rate=3.0, ns=566666673, year=1969)),
    [Gap("A", 1N)],
  )
}

///|
test "an explicitly labelled leap second lies between second 59 and the next minute" {
  let tracker = Tracker::new()
  let before = record(
    "A",
    59,
    1,
    ns=500000000,
    year=2016,
    day=366,
    hour=23,
    minute=59,
  )
  let leap = record("A", 60, 1, year=2016, day=366, hour=23, minute=59)
  let next = record("A", 0, 1, year=2017)
  assert_eq(tracker.step(before), [])
  assert_eq(tracker.step(leap), [])
  assert_eq(tracker.step(next), [Gap("A", 500000000N)])
  assert_eq(tracker.step(leap), [Overlap("A", -1500000000N)])
  let covering = Tracker::new()
  assert_eq(covering.step({ ..before, sample_count: 5, }), [])
  assert_eq(covering.step(leap), [Overlap("A", -2000000000N)])
  assert_eq(covering.step({ ..next, header: { ..next.header, second: 1, }, }), [])
}

///|
test "multi-century signed differences exceed the Int64 nanosecond range" {
  let tracker = Tracker::new()
  assert_eq(tracker.step(record("A", 0, 1, rate=1.0, year=1)), [])
  assert_eq(tracker.step(record("A", 0, 1, rate=1.0, year=9999)), [
    Gap("A", 315506361599000000000N),
  ])
  assert_eq(tracker.step(record("A", 0, 1, rate=1.0, year=1)), [
    Overlap("A", -315506361601000000000N),
  ])
}

///|
fn leap_day_sample(
  id : String,
  year : Int32,
  day : Int32,
  second : Int32,
) -> @mseed.Record {
  record(id, second, 1, rate=1.0, year~, day~, hour=23, minute=59)
}

///|
test "an out-of-order start counts both previously labelled UTC leap seconds" {
  let tracker = Tracker::new()
  let june = leap_day_sample("A", 2015, 181, 60)
  let december = leap_day_sample("A", 2016, 366, 60)
  let before = leap_day_sample("A", 2015, 181, 59)
  assert_eq(tracker.step(june), [])
  assert_eq(tracker.step(december), [Gap("A", 47520000000000000N)])
  assert_eq(tracker.step(before), [Overlap("A", -47520003000000000N)])
}

///|
test "explicit leap labels can arrive in reverse order and count once per minute" {
  let tracker = Tracker::new()
  let december = leap_day_sample("A", 2016, 366, 60)
  let june = leap_day_sample("A", 2015, 181, 60)
  let before = leap_day_sample("A", 2015, 181, 59)
  assert_eq(tracker.step(december), [])
  for _ in 0..<2 {
    assert_eq(tracker.step(june), [Overlap("A", -47520002000000000N)])
    assert_eq(tracker.step(december), [Overlap("A", -1000000000N)])
  }
  // From 23:59:59 to January 1 midnight is 47,520,003 seconds including both
  // leap labels. This long record extends two seconds beyond that frontier.
  assert_eq(tracker.step({ ..before, sample_count: 47520005, }), [
    Overlap("A", -47520003000000000N),
  ])
  assert_eq(tracker.step(record("A", 2, 1, rate=1.0, year=2017)), [])
}

///|
test "learned leap history is isolated by source and discarded with its baseline" {
  let tracker = Tracker::new()
  assert_eq(tracker.step(leap_day_sample("A", 2015, 181, 60)), [])
  assert_eq(tracker.step(leap_day_sample("A", 2016, 366, 60)), [
    Gap("A", 47520000000000000N),
  ])
  assert_eq(tracker.step(record("B", 0, 1, rate=1.0, year=2017)), [])
  assert_eq(tracker.step(leap_day_sample("B", 2015, 181, 59)), [
    Overlap("B", -47520002000000000N),
  ])
  assert_true(tracker.step(record("A", 0, 0)) is [Unassessed("A", _)])
  assert_eq(tracker.step(record("A", 0, 1, rate=1.0, year=2017)), [])
  assert_eq(tracker.step(leap_day_sample("A", 2015, 181, 59)), [
    Overlap("A", -47520002000000000N),
  ])
}
