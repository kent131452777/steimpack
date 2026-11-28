///|
test "codec diagnostics identify the corrupt field and record position" {
  let error : CodecError = ReservedSteim2Mode(2, 7, 3, 3)
  assert_true(error.to_string().contains("frame 2"))
  assert_true(error.to_string().contains("word 7"))
  let mismatch : CodecError = ReverseConstantMismatch(98, 43)
  assert_true(mismatch.to_string().contains("98"))
  assert_true(mismatch.to_string().contains("43"))
}
