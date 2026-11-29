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

///|
test "fractional rates round the stored binary value directly to a nanosecond" {
  // Expected values use exact integer ratios for the binary64 rates.
  assert_eq(elapsed(29.97, 61933L), (2066L, 499833166))
  assert_eq(elapsed(20.01, 64112L), (3203L, 998000999))
  assert_eq(elapsed(8.03125, 526384L), (65541L, 976653696))
  assert_eq(elapsed(40.96, 1L), (0L, 24414062))
}

///|
test "binary periods retain 64-bit offsets and round exact half nanoseconds up" {
  // (2^53 + 1) samples times 2^-30 seconds is 2^23 seconds plus 0.931... ns.
  assert_eq(
    elapsed(-0.000000000931322574615478515625, 9007199254740993L),
    (8388608L, 1),
  )
  assert_eq(elapsed(-0.0009765625, 1L), (0L, 976563))
  assert_eq(elapsed(2000000000.0, 1L), (0L, 1))
}

///|
test "the smallest and largest finite rates respect the calendar bound" {
  let tiny = 1UL.reinterpret_as_double()
  let huge = 0x7fefffffffffffffUL.reinterpret_as_double()
  assert_eq(elapsed(-tiny, 9223372036854775807L), (0L, 0))
  assert_eq(elapsed(huge, 9223372036854775807L), (0L, 0))
  for rate in [tiny, -huge] {
    assert_eq(elapsed(rate, 0L), (0L, 0))
    let rejected = try {
      ignore(elapsed(rate, 1L))
      false
    } catch {
      _ => true
    }
    assert_true(rejected)
  }
}

///|
test "physical sample durations are rounded before calendar limits apply" {
  assert_eq(sample_duration_ns(3.0, 2L), 666666667N)
  assert_eq(sample_duration_ns(-400000000000.5, 1L), 400000000000500000000N)
  assert_eq(
    sample_duration_ns(1000000000.0, 9223372036854775807L),
    9223372036854775807N,
  )
  assert_eq(
    sample_duration_ns(1.0, 9223372036854775807L),
    9223372036854775807000000000N,
  )
}
