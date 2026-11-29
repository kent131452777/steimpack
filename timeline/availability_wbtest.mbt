///|
fn utc(
  second : Int32,
  ns~ : Int32 = 0,
  minute~ : Int32 = 0,
  hour~ : Int32 = 0,
  day~ : Int32 = 1,
  year~ : Int32 = 2024,
) -> @wave.SampleTime {
  { year, day, hour, minute, second, nanosecond: ns, }
}

///|
fn check_span(
  spans : Iter[AvailabilitySpan],
  id : String,
  start : @wave.SampleTime,
  end_exclusive : @wave.SampleTime,
  covered : @bigint.BigInt,
  bridged : @bigint.BigInt,
) -> Unit raise {
  let span = spans.next().unwrap()
  assert_eq(span.source_id, id)
  assert_true(span.start == start)
  assert_true(span.end_exclusive == end_exclusive)
  assert_eq(span.covered_ns, covered)
  assert_eq(span.bridged_ns, bridged)
}

///|
fn header_only(r : @mseed.Record) -> @mseed.Record {
  {
    ..r,
    encoding: 0,
    sample_count: 0,
    payload: b"",
    header: { ..r.header, rate: 0.0, },
  }
}

///|
test "availability unions overlaps and backfills before counting tolerance gaps" {
  let availability = Availability::new(tolerance_ns=3UL)
  for
    r in [
      record("z", 0, 1, rate=1.0),
      record("A", 2, 2, rate=1.0, ns=4),
      record("A", 4, 1, ns=8),
      record("A", 0, 2),
      record("A", 1, 1, rate=-1.0, ns=3),
      record("A", 1, 1, rate=-1.0, ns=3),
      record("A", 1, 1, ns=200000000),
    ] {
    assert_eq(availability.step(r), None)
  }
  let spans = availability.finish()
  check_span(spans, "A", utc(0), utc(4, ns=4), 4000000000N, 4N)
  check_span(spans, "A", utc(4, ns=8), utc(4, ns=500000008), 500000000N, 0N)
  check_span(spans, "z", utc(0), utc(1), 1000000000N, 0N)
  assert_true(spans.next() is None)
}

///|
test "availability learns a source's leap labels from every valid start without inventing coverage" {
  let availability = Availability::new()
  let first = record("A", 59, 62, rate=1.0, ns=500000000)
  let june = header_only(record("A", 60, 0))
  let july = record("A", 60, 3, minute=1, rate=0.0)
  assert_eq(availability.step(first), None)
  assert_eq(
    availability.step({ ..first, header: { ..first.header, source_id: "B", }, }),
    None,
  )
  assert_eq(availability.step(june), None)
  assert_true(availability.step(july) is Some(_))
  assert_eq(availability.step(june), None)
  let spans = availability.finish()
  check_span(
    spans,
    "A",
    utc(59, ns=500000000),
    utc(60, minute=1, ns=500000000),
    62000000000N,
    0N,
  )
  check_span(
    spans,
    "B",
    utc(59, ns=500000000),
    utc(1, minute=2, ns=500000000),
    62000000000N,
    0N,
  )
  assert_true(spans.next() is None)
}

///|
test "availability handles explicit leap starts, old Gregorian dates and sub-nanosecond rounding" {
  let archive = Availability::new()
  assert_eq(
    archive.step(
      record(
        "F",
        59,
        2,
        rate=3.0,
        ns=900000005,
        year=1968,
        day=366,
        hour=23,
        minute=59,
      ),
    ),
    None,
  )
  assert_eq(
    archive.step(
      record("L", 60, 1, ns=750000000, year=2016, day=366, hour=23, minute=59),
    ),
    None,
  )
  assert_eq(
    archive.step(record("early", 0, 1, year=1600, day=60, rate=-12622780800.0)),
    None,
  )
  assert_eq(archive.step(record("rounded empty", 1, 1, rate=1.0e20)), None)
  let spans = archive.finish()
  check_span(
    spans,
    "F",
    utc(59, year=1968, day=366, hour=23, minute=59, ns=900000005),
    utc(0, year=1969, ns=566666672),
    666666667N,
    0N,
  )
  check_span(
    spans,
    "L",
    utc(60, year=2016, day=366, hour=23, minute=59, ns=750000000),
    utc(0, year=2017, ns=250000000),
    500000000N,
    0N,
  )
  check_span(
    spans,
    "early",
    utc(0, year=1600, day=60),
    utc(0, year=2000, day=60),
    12622780800000000000N,
    0N,
  )
  assert_true(spans.next() is None)
}

///|
test "availability reports unknown counts, rates and unsupported dates without splitting known coverage" {
  let archive = Availability::new()
  let empty = header_only(record("A", 17, 0))
  assert_eq(archive.step(empty), None)
  assert_eq(archive.step({ ..empty, version: 2, encoding: 19, }), None)
  assert_true(archive.finish().next() is None)
  assert_eq(archive.step(record("A", 0, 2)), None)
  for
    unassessed in [
      record("A", 4, 0),
      record("A", 5, 5, rate=0.0),
      record("A", 0, 1, year=0),
      record("A", 0, 1, year=10000),
      record("A", 0, 1, year=9999, day=365, rate=-90000.0),
    ] {
    assert_true(archive.step(unassessed) is Some(reason) && reason != "")
  }
  assert_eq(archive.step(record("A", 1, 2)), None)
  let spans = archive.finish()
  check_span(spans, "A", utc(0), utc(2), 2000000000N, 0N)
  assert_true(spans.next() is None)
}

///|
test "availability iterators are independent snapshots of the collected headers" {
  let archive = Availability::new()
  assert_eq(archive.step(record("A", 59, 2, rate=1.0)), None)
  let earlier = archive.finish()
  assert_eq(archive.step(header_only(record("A", 60, 0))), None)
  assert_eq(archive.step(record("0", 3, 2)), None)
  let later = archive.finish()
  check_span(earlier, "A", utc(59), utc(1, minute=1), 2000000000N, 0N)
  assert_true(earlier.next() is None)
  check_span(later, "0", utc(3), utc(4), 1000000000N, 0N)
  check_span(later, "A", utc(59), utc(0, minute=1), 2000000000N, 0N)
  assert_true(later.next() is None)
}

///|
test "deferred calendar-end diagnostics retain offsets and resolve against multiple later leap minutes" {
  let a = Availability::new()
  let sample = record(
    "A",
    59,
    62,
    year=9999,
    day=365,
    hour=23,
    minute=58,
    ns=500000000,
    rate=1.0,
  )
  let earlier = header_only(
    record("A", 60, 0, year=9999, day=365, hour=23, minute=58),
  )
  let last = header_only(
    record("A", 60, 0, year=9999, day=365, hour=23, minute=59),
  )
  assert_eq(a.step(sample, offset=12345678901234UL), None)
  assert_eq(a.step(last), None)
  let unresolved = a.finish_report()
  assert_true(a.finish().next() is None)
  assert_eq(a.step(earlier), None)
  guard unresolved.next()
    is Some(UnassessedRecord("A", start~, offset~, reason~)) else {
    fail("expected a deferred unassessed record")
  }
  assert_true(start == @wave.SampleTime::from_header(sample.header))
  assert_eq(offset, Some(12345678901234UL))
  assert_true(reason.contains("9999"))
  assert_true(unresolved.next() is None)
  let resolved = a.finish_report()
  guard resolved.next() is Some(Span(covered)) else {
    fail("expected coverage")
  }
  assert_true(covered.start == @wave.SampleTime::from_header(sample.header))
  assert_true(
    covered.end_exclusive ==
    utc(60, year=9999, day=365, hour=23, minute=59, ns=500000000),
  )
  assert_eq(covered.covered_ns, 62000000000N)
  assert_eq(covered.bridged_ns, 0N)
  assert_true(resolved.next() is None)
}

///|
test "the final leap fraction is representable and the instant beyond it is unassessed" {
  let a = Availability::new()
  let last = record(
    "A",
    60,
    1,
    year=9999,
    day=365,
    hour=23,
    minute=59,
    ns=999999998,
    rate=1000000000.0,
  )
  assert_eq(a.step(last), None)
  assert_true(
    a.step({ ..last, header: { ..last.header, nanosecond: 999999999, }, })
    is Some(_),
  )
  assert_true(a.step(record("A", 0, 1, rate=1.0e-300)) is Some(_))
  let spans = a.finish()
  check_span(
    spans,
    "A",
    @wave.SampleTime::from_header(last.header),
    utc(60, year=9999, day=365, hour=23, minute=59, ns=999999999),
    1N,
    0N,
  )
  assert_true(spans.next() is None)
}

///|
/// An independent full union on a half-second grid. Generate civil labels in
/// order, then paint physical sample durations into a bitmap and count its bits.
fn check_bitmap(
  spans : Iter[AvailabilitySpan],
  records : Array[@mseed.Record],
  id : String,
  tolerance_ticks : Int32,
) -> Unit raise {
  let leap = Array::make(5, false)
  for r in records {
    if r.header.source_id == id && r.header.second == 60 {
      leap[r.header.minute] = true
    }
  }
  let clock = []
  for minute, marked in leap {
    let limit = if marked { 61 } else { 60 }
    for second in 0..<limit {
      clock.push(utc(second, minute~))
      clock.push(utc(second, minute~, ns=500000000))
    }
  }
  let occupied = Array::make(clock.length(), false)
  for r in records {
    let h = r.header
    if h.source_id == id && r.sample_count > 0 && h.rate != 0.0 {
      let offset = clock
        .search(utc(h.second, minute=h.minute, ns=h.nanosecond))
        .unwrap()
      let width = if h.rate == 2.0 { 1 } else if h.rate == 1.0 { 2 } else { 4 }
      for i in offset..<(offset + r.sample_count * width) {
        occupied[i] = true
      }
    }
  }
  let ticks = []
  for i, bit in occupied {
    if bit {
      ticks.push(i)
    }
  }
  let mut next = 0
  while next < ticks.length() {
    let first = next
    let start = ticks[next]
    next += 1
    while next < ticks.length() &&
          ticks[next] - ticks[next - 1] - 1 <= tolerance_ticks {
      next += 1
    }
    let end = ticks[next - 1] + 1
    let count = next - first
    check_span(
      spans,
      id,
      clock[start],
      clock[end],
      @bigint.BigInt::from_int(count) * 500000000N,
      @bigint.BigInt::from_int(end - start - count) * 500000000N,
    )
  }
}

///|
test "permutations of mixed-source archives agree with a full bitmap union" {
  let options = [
    record("A", 59, 16, ns=500000000),
    record("A", 0, 58, rate=1.0, minute=1),
    record("A", 59, 5, rate=-2.0, minute=1),
    header_only(record("A", 60, 0)),
    record("A", 60, 1, minute=1, ns=500000000),
    record("A", 4, 1, minute=2),
    record("A", 5, 1, minute=2),
    record("B", 58, 1, rate=-2.0),
    record("B", 60, 2, minute=1),
    record("B", 1, 4, minute=2),
    record("B", 60, 2, rate=0.0),
  ]
  for archive_index in 0..<24 {
    let mut seed = (archive_index + 1).reinterpret_as_uint()
    fn choice(limit : Int32) -> Int32 {
      seed = seed * 1664525U + 1013904223U
      ((seed >> 12) % limit.reinterpret_as_uint()).reinterpret_as_int()
    }
    let records = Array::makei(18, _ => options[choice(options.length())])
    let tolerance = archive_index % 4
    for _ in 0..<4 {
      for i in 0..<records.length() {
        records.swap(i, i + choice(records.length() - i))
      }
      let archive = Availability::new(
        tolerance_ns=tolerance.to_uint64() * 500000000UL,
      )
      for r in records {
        ignore(archive.step(r))
      }
      let spans = archive.finish()
      check_bitmap(spans, records, "A", tolerance)
      check_bitmap(spans, records, "B", tolerance)
      assert_true(spans.next() is None)
    }
  }
}
