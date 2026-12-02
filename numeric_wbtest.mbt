///|
test "float verification checks the whole extent and permits legacy padding" {
  for (encoding, width) in [(4, 4), (5, 8)] {
    let rec = @mseed.parse(
      @mseed.make_v3(test_header(), encoding, 2, Bytes::make(2 * width, 0)),
    )
    verify_samples(rec)
    let padded = { ..rec, payload: rec.payload + b"\xff", }
    verify_samples({ ..padded, version: 2, })
    for
      invalid in [
        padded,
        { ..rec, sample_count: 2147483647, },
        { ..rec, payload: rec.payload[:2 * width - 1].to_owned(), },
      ] {
      assert_true((Ok(verify_samples(invalid)) catch { e => Err(e) }) is Err(_))
    }
  }
}

///|
test "float reads preserve IEEE classes and signed zero in either payload order" {
  let f32 = b"\x00\x00\x00\x00\x00\x00\x00\x80\x00\x00\x80\x7f\x00\x00\x80\xff" +
    b"\x34\x12\xc0\x7f\x01\x00\x00\x00\x00\x00\x50\xc0"
  let f64 = b"\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x80" +
    b"\x00\x00\x00\x00\x00\x00\xf0\x7f\x00\x00\x00\x00\x00\x00\xf0\xff" +
    b"\x45\x23\x01\x00\x00\x00\xf8\xff\x01\x00\x00\x00\x00\x00\x00\x00" +
    b"\x00\x00\x00\x00\x00\x00\x0a\xc0"
  for
    (encoding, width, payload, smallest) in [
      (4, 4, f32, 0x36a0000000000000UL),
      (5, 8, f64, 1UL),
    ] {
    let base = @mseed.parse(@mseed.make_v3(test_header(), encoding, 7, payload))
    let reversed = Bytes::makei(payload.length(), i => {
      let start = i / width * width
      payload[start + width - 1 - i % width]
    })
    for
      record in [
        base,
        { ..base, version: 2, },
        {
          ..base,
          version: 2,
          little_endian: false,
          payload: reversed + b"\xac",
        },
      ] {
      let values = samples_f64(record)
      assert_eq(values.length(), 7)
      assert_eq(values[0].reinterpret_as_uint64(), 0UL)
      assert_eq(values[1].reinterpret_as_uint64(), 0x8000000000000000UL)
      assert_true(values[2].is_pos_inf())
      assert_true(values[3].is_neg_inf())
      assert_true(values[4].is_nan())
      assert_eq(values[5].reinterpret_as_uint64(), smallest)
      assert_eq(values[6], -3.25)
      assert_eq(samples_f64_range(record, 5, 7), [values[5], -3.25])
      assert_eq(samples_f64_range(record, 7, 7), [])
      assert_true(
        (Ok(samples_range(record, 0, 0)) catch { e => Err(e) }) is Err(_),
      )
    }
  }
}

///|
test "numeric clipping validates float extents and rejects invalid bounds and opaque data" {
  for (encoding, width) in [(4, 4), (5, 8)] {
    let rec = @mseed.parse(
      @mseed.make_v3(test_header(), encoding, 2, Bytes::make(2 * width, 0)),
    )
    for (first, end) in [(-1, 0), (2, 1), (2, 3)] {
      assert_true(
        (Ok(samples_f64_range(rec, first, end)) catch { e => Err(e) }) is Err(_),
      )
    }
    for
      bad in [
        { ..rec, payload: rec.payload[:width].to_owned(), },
        { ..rec, payload: rec.payload + b"\xff", },
        { ..rec, sample_count: 0, },
        { ..rec, encoding: 19, },
      ] {
      assert_true(
        (Ok(samples_f64_range(bad, 0, 0)) catch { e => Err(e) }) is Err(_),
      )
    }
  }
  let empty = @mseed.parse(
    @mseed.make_v3({ ..test_header(), rate: 0.0, }, 0, 0, b""),
  )
  assert_eq(samples_f64(empty), [])
  assert_eq(samples_f64({ ..empty, version: 2, encoding: 5, }), [])
}

///|
test "integer PCM and Steim values widen exactly and clipping still checks Xn" {
  let pcm16 = @mseed.parse(
    @mseed.make_v3(test_header(), 1, 2, b"\x00\x80\xff\x7f"),
  )
  let pcm32 = @mseed.parse(
    @mseed.make_v3(test_header(), 3, 2, b"\x00\x00\x00\x80\xff\xff\xff\x7f"),
  )
  assert_eq(samples_f64(pcm16), [-32768.0, 32767.0])
  assert_eq(samples_f64(pcm32), [-2147483648.0, 2147483647.0])
  for encoding in [@codec.Steim1, @codec.Steim2] {
    let (wire, _) = pack_record(
      test_header(),
      encoding,
      [-2, 1, -11, 42],
      max_frames=1,
    )
    let record = @mseed.parse(wire)
    assert_eq(samples_f64_range(record, 1, 3), [1.0, -11.0])
    let bad = Bytes::makei(record.payload.length(), i => {
      if i == 11 {
        43
      } else {
        record.payload[i]
      }
    })
    for end in [0, 1] {
      let result = Ok(samples_f64_range({ ..record, payload: bad, }, 0, end)) catch {
        e => Err(e)
      }
      guard result is Err(InvalidWaveform(reason)) else {
        fail("expected corrupt Xn")
      }
      assert_true(reason.contains("Xn"))
    }
  }
}
