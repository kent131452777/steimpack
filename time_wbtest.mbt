///|
test "nanosecond sample times carry across leap years without losing the input fraction" {
  let start : SampleTime = {
    year: 2024,
    day: 366,
    hour: 23,
    minute: 59,
    second: 59,
    nanosecond: 999999999,
  }
  let end = time_at(start, 20.0, 1L)
  assert_eq(end.year, 2025)
  assert_eq(end.day, 1)
  assert_eq(end.hour, 0)
  assert_eq(end.second, 0)
  assert_eq(end.nanosecond, 49999999)
}

///|
test "an explicit leap second survives a fraction, then rolls to the next minute" {
  let start : SampleTime = {
    year: 2016,
    day: 366,
    hour: 23,
    minute: 59,
    second: 60,
    nanosecond: 100000000,
  }
  let inside = time_at(start, 2.0, 1L)
  assert_eq(inside.second, 60)
  assert_eq(inside.nanosecond, 600000000)
  let next = time_at(start, -1.0, 1L)
  assert_eq(next.year, 2017)
  assert_eq(next.day, 1)
  assert_eq(next.second, 0)
  assert_eq(next.nanosecond, 100000000)
}

///|
test "use the original timebase at a fractional rate and beyond signed 32-bit indices" {
  let start : SampleTime = {
    year: 2020,
    day: 1,
    hour: 0,
    minute: 0,
    second: 0,
    nanosecond: 7,
  }
  assert_eq(time_at(start, 3.0, 2L).nanosecond, 666666674)
  assert_eq(time_at(start, -0.25, 3L).nanosecond, 750000007)
  let later = time_at(start, 1000000000.0, 4294967297L)
  assert_eq(later.second, 4)
  assert_eq(later.nanosecond, 294967304)
}
