///|
test "encoder emits the big-endian words found in the FDSN reference series" {
  // First data words of FDSN reference-sinusoid-steim{1,2}.mseed3
  // and EarthScope libmseed v3.6.0 reference-testdata-steim{1,2}.mseed2.
  let (s1, n1) = encode(Steim1, [0, 6, 10, 10], max_frames=1)
  assert_eq(n1, 4)
  assert_eq(s1, test_words([0x01000000, 0, 10, 0x00060400]))
  let (s2, n2) = encode(Steim2, [0, 6, 10, 10, 6, 0, -7], max_frames=1)
  assert_eq(n2, 7)
  assert_eq(s2, test_words([0x03000000, 0, 0xfffffff9, 0x80640ca9]))
}

///|
test "encoding exercises each Steim-2 width with a hand-checked word" {
  let cases : Array[(UInt32, UInt32, Array[Int32])] = [
    (3, 0x8087f019, [100, 92, 99, 98, 98, 99, 92]),
    (3, 0x40f87cf8, [100, 115, 99, 98, 105, 97]),
    (3, 0x007e0fc1, [100, 131, 99, 98, 99]),
    (1, 0x007f80f5, [100, 227, 99, 88]),
    (2, 0xc007fe00, [100, 611, 99]),
    (2, 0x80004000, [100, -16284]),
    (2, 0x40000000, [100]),
  ]
  for (control, word, values) in cases {
    let (payload, count) = encode(Steim2, values, max_frames=1)
    let xn = values[values.length() - 1].reinterpret_as_uint()
    assert_eq(count, values.length())
    assert_eq(payload, test_words([control << 24, 100, xn, word]))
  }
}

///|
test "Steim-1 halfwords and full signed words use network byte order" {
  let (shorts, n) = encode(Steim1, [0, 32767], max_frames=1)
  assert_eq(n, 2)
  assert_eq(shorts, test_words([0x02000000, 0, 32767, 0x00007fff]))
  let (words, n) = encode(Steim1, [0, 60000, -70000], max_frames=1)
  assert_eq(n, 3)
  assert_eq(
    words,
    test_words([0x03f00000, 0, 0xfffeee90, 0, 60000, 0xfffe0430]),
  )
}

///|
test "a final three-byte group fits in the last Steim-1 word" {
  let values = Array::makei(12, i => i * 100000)
  values.append([1100001, 1100002, 1100003, 1600000])
  let (payload, count) = encode(Steim1, values, max_frames=1)
  assert_eq(count, 15)
  assert_eq(payload[60:], b"\x01\x01\x01\x00"[:])
  assert_eq(decode(Steim1, payload, count), values[:15].to_owned())
}

///|
test "packing preserves a run of four small differences between larger jumps" {
  let values = Array::makei(10, i => i * 100000)
  values.append([900500, 900501, 900502, 900503, 900504, 1000504])
  let (payload, count) = encode(Steim1, values, max_frames=1)
  assert_eq(count, 16)
  assert_eq(decode(Steim1, payload, count), values)
}

///|
test "the first frame reserves two constant words and later frames reclaim them" {
  let values = Array::makei(250, i => i - 127)
  for (encoding, first, two) in [(Steim1, 52, 112), (Steim2, 91, 196)] {
    for (frames, want) in [(1, first), (2, two)] {
      let (payload, count) = encode(encoding, values, max_frames=frames)
      assert_eq(count, want)
      assert_eq(payload.length(), 64 * frames)
      assert_eq(decode(encoding, payload, count), values[:want].to_owned())
    }
  }
}

///|
test "Steim-2 splits before unrepresentable positive, negative and rail-to-rail steps" {
  let values = [
    0, -536870912, -1, 536870911, 536870910, -3, -2147483648, 2147483647,
  ]
  let mut at = 0
  // Two boundary steps fit. The following positive and negative steps miss
  // their signed limits by one. Finally each rail starts a fresh record.
  for want in [3, 2, 1, 1, 1] {
    let (payload, count) = encode(Steim2, values[at:], max_frames=3)
    assert_eq(count, want)
    assert_eq(decode(Steim2, payload, count), values[at:at + want].to_owned())
    at = at + want
  }
  assert_eq(at, values.length())
}

///|
test "Steim-1 uses the full signed 32-bit sample domain" {
  let values = [0, -2147483648, 2147483647, -2147483648, 0, 2147483647]
  let (payload, count) = encode(Steim1, values, max_frames=1)
  assert_eq(count, values.length())
  assert_eq(decode(Steim1, payload, count), values)
}

///|
test "empty input, nonpositive frame budgets and oversized capacity requests" {
  let (empty, n) = encode(Steim1, [], max_frames=1)
  assert_eq(n, 0)
  assert_eq(empty, b"")
  for limit in [-1, 0] {
    let error = try {
      ignore(encode(Steim2, [1], max_frames=limit))
      None
    } catch {
      e => Some(e)
    }
    assert_true(error is Some(InvalidFrameBudget(_)))
  }
  let (payload, count) = encode(Steim2, [7], max_frames=2147483647)
  assert_eq(count, 1)
  assert_eq(payload.length(), 64)
}
