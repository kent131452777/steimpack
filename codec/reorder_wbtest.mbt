///|
test "Steim byte-order conversion needs the count of a nonempty payload" {
  for little in [true, false] {
    assert_eq(to_big_endian(Steim1, b"", 0, little_endian=little), b"")
    let result = Ok(
      to_big_endian(Steim2, Bytes::make(64, 0), 0, little_endian=little),
    ) catch {
      error => Err(error)
    }
    assert_true(result is Err(InvalidSampleCount(0)))
  }
}
