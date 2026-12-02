///|
/// Verify one Steim payload through Xn and return its frames in big-endian
/// order. Keep the frame count, packing choices, d0 and the entire last word.
/// Already big-endian payloads are returned unchanged. For little-endian
/// input, unused words and controls after the declared samples are zeroed.
pub fn to_big_endian(
  encoding : Encoding,
  payload : Bytes,
  sample_count : Int32,
  little_endian~ : Bool = false,
) -> Bytes raise CodecError {
  if sample_count == 0 && !payload.is_empty() {
    raise InvalidSampleCount(0)
  }
  let (_, last_word) = integrate(
    encoding, payload, sample_count, 0, 0, little_endian,
  )
  if !little_endian || payload.is_empty() {
    return payload
  }
  let out : FixedArray[Byte] = FixedArray::make(payload.length(), 0)
  for at in [4, 8] {
    out.unsafe_write_uint32_be(
      at,
      read_word(payload, at, true).reinterpret_as_uint(),
    )
  }
  let last_frame = last_word / 64
  for frame in 0..<=last_frame {
    let offset = frame * 64
    let end_slot = if frame == last_frame { last_word % 64 / 4 } else { 15 }
    let control = read_word(payload, offset, true).reinterpret_as_uint()
    let unused_bits = (15 - end_slot) * 2
    out.unsafe_write_uint32_be(offset, control >> unused_bits << unused_bits)
    let first_slot = if frame == 0 { 3 } else { 1 }
    for slot in first_slot..<=end_slot {
      let at = offset + slot * 4
      let code = ((control >> ((15 - slot) * 2)) & 3).reinterpret_as_int()
      if code == 0 {
        // The format assigns no numeric byte order to a special word.
        out.blit_from_bytes(at, payload, at, 4)
      } else {
        let word = packed_word(encoding, payload, at, code, true)
        out.unsafe_write_uint32_be(at, word.reinterpret_as_uint())
      }
    }
  }
  Bytes::from_array(out)
}
