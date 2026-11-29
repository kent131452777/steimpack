///|
test "clipping integrates from X0 through Xn in either byte order" {
  let big = test_words([0x01000000, 5, 11, 0x00010203])
  let little = test_frame(
    b"\x00\x00\x00\x01\x05\x00\x00\x00\x0b\x00\x00\x00\x00\x01\x02\x03",
  )
  for (payload, little_endian) in [(big, false), (little, true)] {
    for format in [Steim1, Steim2] {
      assert_eq(decode_range(format, payload, 4, 1, 3, little_endian~), [6, 8])
      assert_eq(decode_range(format, payload, 4, 3, 4, little_endian~), [11])
      let bad_xn = Bytes::makei(64, i => {
        if i == (if little_endian { 8 } else { 11 }) {
          19
        } else {
          payload[i]
        }
      })
      assert_true(
        (Ok(decode_range(format, bad_xn, 4, 1, 2, little_endian~)) catch {
          e => Err(e)
        })
        is Err(ReverseConstantMismatch(19, 11)),
      )
      assert_true(
        (Ok(decode_range(format, bad_xn, 4, 0, 0, little_endian~)) catch {
          e => Err(e)
        })
        is Err(ReverseConstantMismatch(19, 11)),
      )
    }
  }
}

///|
test "clipping reports invalid packed words after the requested samples and rejects invalid indices" {
  let bad = test_words([0x01800000, 5, 14, 0x00010203, 0x00000003])
  assert_true(
    (Ok(decode_range(Steim2, bad, 5, 0, 1)) catch { e => Err(e) })
    is Err(ReservedSteim2Mode(0, 4, 2, 0)),
  )
  let valid = test_words([0x01000000, 5, 11, 0x00010203])
  for range in [(-1, 2), (3, 2), (0, 5)] {
    let (start, end) = range
    let result = Ok(decode_range(Steim1, valid, 4, start, end)) catch {
      e => Err(e)
    }
    guard result is Err(error) else { fail("expected a sample range error") }
    guard error is InvalidSampleRange(actual_start, actual_end, count) else {
      fail(error.to_string())
    }
    assert_eq((actual_start, actual_end, count), (start, end, 4))
    assert_eq(
      error.to_string(),
      "invalid sample range [\{start}, \{end}) for 4 samples",
    )
  }
  assert_true(
    (Ok(decode_range(Steim1, valid, -1, 0, -1)) catch { e => Err(e) })
    is Err(InvalidSampleCount(-1)),
  )
}
