///|
/// The arguments are the first bytes of a 64-byte frame in on-disk order.
fn test_frame(prefix : Bytes) -> Bytes {
  Bytes::makei(64, i => if i < prefix.length() { prefix[i] } else { b'\x00' })
}

///|
/// Lay out literal network-order words, filling unused slots with zeroes.
fn test_words(words : ArrayView[UInt32]) -> Bytes {
  Bytes::makei(64, i => {
    if i / 4 < words.length() {
      (words[i / 4] >> (24 - i % 4 * 8)).to_byte()
    } else {
      b'\x00'
    }
  })
}

///|
test "Steim-1 integrates signed 8, 16 and 32 bit differences and skips d0" {
  let payload = test_words([0x01b00000, 1000, 1002, 0x63807fff, 0x80007fff, 5])
  verify(Steim1, payload, 7)
  assert_eq(decode(Steim1, payload, 7), [1000, 872, 999, 998, -31770, 997, 1002])
}

///|
test "Steim-2 word layouts in SEED 2.4 Appendix B, figures 13 and 14" {
  // First word is a stand-alone nonzero d0. Each following literal exercises
  // every field, including its high sign bit, for one layout.
  let cases : Array[(UInt32, UInt32, Array[Int32])] = [
    (3, 0x878f0169, [100, 107, 99, 98, 98, 99, 105, 98]),
    (3, 0x60f07cf8, [100, 84, 99, 99, 98, 105, 97]),
    (3, 0x207ff001, [100, 68, 99, 98, 98, 99]),
    (1, 0x807fff03, [100, -28, 99, 98, 101]),
    (2, 0xe007ffeb, [100, -412, 99, 78]),
    (2, 0xa0003fff, [100, -16284, 99]),
    (2, 0x60000000, [100, -536870812]),
    (2, 0x5fffffff, [100, 536871011]),
  ]
  for (code, packed, expected) in cases {
    let xn = expected[expected.length() - 1].reinterpret_as_uint()
    let frame = test_words([
      0x02000000 | (code << 22),
      100,
      xn,
      0x40000029,
      packed,
    ])
    verify(Steim2, frame, expected.length())
    assert_eq(decode(Steim2, frame, expected.length()), expected)
  }
}

///|
test "legacy little-endian byte and halfword lanes stay in acquisition order" {
  // Excerpts of EarthScope libmseed v3.6.0 test/data/*-LE.mseed2, using
  // local X0, Xn and controls for each excerpt. The first four Steim-1
  // bytes are from frame 0, the two halfwords from frame 1, word 9.
  let bytes = test_frame(
    b"\x00\x00\x00\x01\x00\x00\x00\x00\x0a\x00\x00\x00\x00\x06\x04\x00",
  )
  verify(Steim1, bytes, 4, little_endian=true)
  verify(Steim2, bytes, 4, little_endian=true)
  assert_eq(decode(Steim1, bytes, 4, little_endian=true), [0, 6, 10, 10])
  assert_eq(decode(Steim2, bytes, 4, little_endian=true), [0, 6, 10, 10])
  let shorts = test_frame(
    b"\x00\x00\x80\x03\xc2\x00\x00\x00\xe8\xff\xff\xff\x07\x00\x00\x00\xac\xff\x7a\xff",
  )
  verify(Steim1, shorts, 3, little_endian=true)
  assert_eq(decode(Steim1, shorts, 3, little_endian=true), [194, 110, -24])
  // The first packed Steim-2 word from frame 0 is a little-endian 7 x 4.
  let packed = test_frame(
    b"\x00\x00\x00\x03\x00\x00\x00\x00\xf9\xff\xff\xff\xa9\x0c\x64\x80",
  )
  verify(Steim2, packed, 7, little_endian=true)
  assert_eq(decode(Steim2, packed, 7, little_endian=true), [
    0, 6, 10, 10, 6, 0, -7,
  ])
}

///|
test "the declared count delimits unused final lanes and trailing frames" {
  // The final unused byte is deliberately nonzero. The next control and the
  // next frame contain reserved values that fall after the last sample.
  let frame = test_words([0x01c00000, 0, 3, 0x630102fe, 0xffffffff])
  let payload = frame + Bytes::make(64, b'\xff')
  verify(Steim2, payload, 3)
  assert_eq(decode(Steim2, payload, 3), [0, 1, 3])
}

///|
test "the first difference can follow special words in a later frame" {
  let first = test_words([0, 450, 449, 0xdeadbeef])
  let second = test_words([0x20000000, 0x04d2ffff])
  verify(Steim1, first + second, 2)
  assert_eq(decode(Steim1, first + second, 2), [450, 449])
}

///|
test "header-only payloads and signed integration across the 32-bit boundary" {
  verify(Steim2, b"", 0)
  assert_eq(decode(Steim2, b"", 0), [])
  let unused = Bytes::make(64, b'\xff')
  verify(Steim1, unused, 0)
  assert_eq(decode(Steim1, unused, 0), [])
  let frame = test_words([
    0x01c00000, 0x7fffffff, 0x7fffffff, 0x0a01ff01, 0xffffffff,
  ])
  verify(Steim1, frame, 5)
  assert_eq(decode(Steim1, frame, 5), [
    2147483647, -2147483648, 2147483647, -2147483648, 2147483647,
  ])
}

///|
fn decode_error(
  encoding : Encoding,
  data : Bytes,
  count : Int32,
) -> CodecError? raise {
  let decoded = try {
    ignore(decode(encoding, data, count))
    None
  } catch {
    e => Some(e)
  }
  let verified = try {
    verify(encoding, data, count)
    None
  } catch {
    e => Some(e)
  }
  assert_eq(verified.map(e => e.to_string()), decoded.map(e => e.to_string()))
  verified
}

///|
test "bad frame lengths and unrealistic sample counts fail before allocation" {
  assert_true(decode_error(Steim1, b"", 1) is Some(_))
  assert_true(decode_error(Steim1, b"x", 0) is Some(InvalidPayloadLength(1)))
  assert_true(
    decode_error(Steim1, Bytes::make(63, 0), 1)
    is Some(InvalidPayloadLength(63)),
  )
  assert_true(
    decode_error(Steim2, Bytes::make(65, 0), 1)
    is Some(InvalidPayloadLength(65)),
  )
  assert_true(decode_error(Steim1, b"", -1) is Some(InvalidSampleCount(-1)))
  assert_true(
    decode_error(Steim2, Bytes::make(64, 0), 2147483647)
    is Some(InvalidSampleCount(_)),
  )
  assert_true(
    decode_error(Steim1, Bytes::make(64, 0), 53) is Some(InvalidSampleCount(53)),
  )
}

///|
test "missing packed differences cannot be replaced with constants or padding" {
  assert_true(
    decode_error(Steim1, test_words([0, 5, 5]), 1)
    is Some(TooFewDifferences(1, 0)),
  )
  let one = test_words([0x03000000, 5, 5, 0])
  assert_true(decode_error(Steim1, one, 2) is Some(TooFewDifferences(2, 1)))
}

///|
test "mismatching reverse integration constant reports expected and actual sample" {
  let frame = test_words([0x01000000, 5, 19, 0x00010203])
  assert_true(
    decode_error(Steim2, frame, 4) is Some(ReverseConstantMismatch(19, 11)),
  )
}

///|
test "reserved controls and Steim-2 selectors report their location" {
  for control in [0x40000000U, 0x10000000U, 0x04000000U] {
    let frame = test_words([control, 4, 4])
    assert_true(decode_error(Steim1, frame, 1) is Some(InvalidFrameControl(0)))
  }
  let first = test_words([0, 4, 4])
  let bad_control = test_words([0x40000000, 0])
  assert_true(
    decode_error(Steim2, first + bad_control, 1) is Some(InvalidFrameControl(1)),
  )
  let missing_dnib = test_words([0x02000000, 4, 4, 0x3fffffff])
  assert_true(
    decode_error(Steim2, missing_dnib, 1)
    is Some(ReservedSteim2Mode(0, 3, 2, 0)),
  )
  let reserved_dnib = test_words([0x30000000, 0xc0000000])
  assert_true(
    decode_error(Steim2, first + reserved_dnib, 1)
    is Some(ReservedSteim2Mode(1, 1, 3, 3)),
  )
}
