///|
fn read_word(data : Bytes, offset : Int32, little : Bool) -> Int32 {
  let a = data[offset].to_int()
  let b = data[offset + 1].to_int()
  let c = data[offset + 2].to_int()
  let d = data[offset + 3].to_int()
  if little {
    a | (b << 8) | (c << 16) | (d << 24)
  } else {
    (a << 24) | (b << 16) | (c << 8) | d
  }
}

///|
// Byte differences stay in acquisition order. Steim-1 stores each halfword
// individually in the declared byte order. Other modes pack a single integer.
fn packed_word(
  encoding : Encoding,
  data : Bytes,
  offset : Int32,
  control : Int32,
  little : Bool,
) -> Int32 {
  let word = read_word(data, offset, little && control != 1)
  if little && encoding is Steim1 && control == 2 {
    (word << 16) | ((word >> 16) & 0xffff)
  } else {
    word
  }
}

///|
/// Decode one record's consecutive 64-byte frames. Set `little_endian` for
/// legacy miniSEED 2 payloads declared little-endian in blockette 1000.
/// The sample count includes X0. The corresponding packed d0 links records
/// and is skipped. After the declared count, Appendix B of SEED 2.4 allows
/// unused fields and words. The final decoded sample must match Xn.
///
/// A zero sample count returns an empty array. At most 16,777,216 samples
/// can be decoded in one call.
pub fn decode(
  encoding : Encoding,
  payload : Bytes,
  sample_count : Int32,
  little_endian~ : Bool = false,
) -> Array[Int32] raise CodecError {
  integrate(encoding, payload, sample_count, 0, sample_count, little_endian).0
}

///|
/// Validate the packed differences and Xn using the same rules as `decode`,
/// keeping only the running sample value and count.
pub fn verify(
  encoding : Encoding,
  payload : Bytes,
  sample_count : Int32,
  little_endian~ : Bool = false,
) -> Unit raise CodecError {
  ignore(integrate(encoding, payload, sample_count, 0, 0, little_endian))
}

///|
/// Retain only indices in `[start, end)`. The full record must have the
/// declared frame capacity and integrate through Xn, even for an empty range.
/// Invalid bounds raise `SampleRangeError`. Invalid Steim data raises `CodecError`.
pub fn decode_range(
  encoding : Encoding,
  payload : Bytes,
  sample_count : Int32,
  start : Int32,
  end : Int32,
  little_endian~ : Bool = false,
) -> Array[Int32] raise {
  guard start >= 0 && start <= end && end <= sample_count else {
    validate_sample_count(sample_count)
    raise InvalidSampleRange(start, end, sample_count)
  }
  integrate(encoding, payload, sample_count, start, end, little_endian).0
}

///|
fn validate_sample_count(count : Int32) -> Unit raise CodecError {
  if count < 0 || count > MaxSamples {
    raise InvalidSampleCount(count)
  }
}

///|
// Also return the byte offset of the last consumed packed word. This bounds
// byte-order conversion even if unused frames contain stale controls.
fn integrate(
  encoding : Encoding,
  payload : Bytes,
  sample_count : Int32,
  start : Int32,
  end : Int32,
  little_endian : Bool,
) -> (Array[Int32], Int32) raise CodecError {
  validate_sample_count(sample_count)
  if payload.length() % 64 != 0 || (sample_count > 0 && payload.is_empty()) {
    raise InvalidPayloadLength(payload.length())
  }
  if sample_count == 0 {
    return ([], 0)
  }
  let frames = payload.length() / 64
  let max_lanes = if encoding is Steim1 { 4 } else { 7 }
  let min_words = (sample_count - 1) / max_lanes + 1
  if frames < (min_words + 16) / 15 {
    raise InvalidSampleCount(sample_count)
  }
  let samples = Array::make(end - start, 0)
  let mut current = read_word(payload, 4, little_endian)
  let reverse = read_word(payload, 8, little_endian)
  let mut found = 0
  for frame in 0..<frames {
    let offset = frame * 64
    let control = read_word(payload, offset, little_endian)
    let first_word = if frame == 0 { 3 } else { 1 }
    if control >> (32 - first_word * 2) != 0 {
      raise InvalidFrameControl(frame)
    }
    for slot in first_word..<16 {
      let code = (control >> ((15 - slot) * 2)) & 3
      if code == 0 {
        continue
      }
      let at = offset + slot * 4
      let word = packed_word(encoding, payload, at, code, little_endian)
      let dnib = (word >> 30) & 3
      let (lanes, width) = match (encoding, code, dnib) {
        (_, 1, _) => (4, 8)
        (Steim1, 2, _) => (2, 16)
        (Steim1, 3, _) => (1, 32)
        (Steim2, 2, 1) => (1, 30)
        (Steim2, 2, 2) => (2, 15)
        (Steim2, 2, 3) => (3, 10)
        (Steim2, 3, 0) => (5, 6)
        (Steim2, 3, 1) => (6, 5)
        (Steim2, 3, 2) => (7, 4)
        _ => raise ReservedSteim2Mode(frame, slot, code, dnib)
      }
      for lane in 0..<lanes {
        if found > 0 {
          let field = word >> ((lanes - 1 - lane) * width)
          let difference = field << (32 - width) >> (32 - width)
          // SEED integrates signed 32-bit values, including wrap at the rails.
          current = current + difference
        }
        if found < end && found >= start {
          samples[found - start] = current
        }
        found += 1
        if found == sample_count {
          if current != reverse {
            raise ReverseConstantMismatch(reverse, current)
          }
          return (samples, at)
        }
      }
    }
  }
  raise TooFewDifferences(sample_count, found)
}
