///|
test "a record with an unknown sample count keeps its raw payload accessible" {
  let zeroes = Bytes::makei(64, _ => 0)
  let record = @mseed.parse(@mseed.make_v3(test_header(), 11, 0, zeroes))
  assert_eq(record.payload, zeroes)
  let refused = try {
    ignore(samples(record))
    false
  } catch {
    _ => true
  }
  assert_true(refused)
}
