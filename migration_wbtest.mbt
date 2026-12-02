///|
fn migration_source(
  encoding : Int32,
  count : Int32,
  payload : Bytes,
  little~ : Bool,
) -> @mseed.Record {
  {
    header: {
      ..test_header(),
      flags: 7,
      publication: 4,
      rate: -2.0,
      extra: b"{ \"vendor\": 1, \"vendor\": 2 }\n",
    },
    version: 2,
    encoding,
    sample_count: count,
    little_endian: little,
    payload,
    byte_length: 256,
    unmapped_blockettes: [],
  }
}

///|
fn migration_error(record : @mseed.Record) -> String {
  try {
    ignore(migrate_record(record))
    ""
  } catch {
    InvalidWaveform(message) => message
  }
}

///|
test "fixed-width migration preserves every sample bit and trims only legacy padding" {
  let cases = [
    (1, b"\x80\x00\xff\xfe", b"\x00\x80\xfe\xff"),
    (
      3, b"\x80\x00\x00\x00\x01\x23\x45\x67", b"\x00\x00\x00\x80\x67\x45\x23\x01",
    ),
    // Negative zero and a signaling NaN with a payload in each precision.
    (
      4, b"\x80\x00\x00\x00\xff\x80\x12\x34", b"\x00\x00\x00\x80\x34\x12\x80\xff",
    ),
    (
      5, b"\x80\x00\x00\x00\x00\x00\x00\x00\x7f\xf0\x01\x23\x45\x67\x89\xab", b"\x00\x00\x00\x00\x00\x00\x00\x80\xab\x89\x67\x45\x23\x01\xf0\x7f",
    ),
  ]
  for (encoding, big, little) in cases {
    for (is_little, data) in [(true, little), (false, big)] {
      let source = migration_source(
        encoding,
        2,
        data + b"\xa5",
        little=is_little,
      )
      let wire = migrate_record(source)
      let out = @mseed.parse(wire)
      assert_eq((out.version, out.encoding, out.sample_count), (3, encoding, 2))
      assert_eq(out.payload, little)
      assert_true(out.header == source.header)
      assert_eq(migrate_record(out), wire)
    }
  }
}

///|
test "little-endian Steim-1 migration keeps inter-record and mixed-width differences" {
  let input = b"\x00\x00\xb8\x01\xe8\x03\x00\x00\xea\x03\x00\x00" +
    b"\x63\x80\x7f\xff\x00\x80\xff\x7f\x05\x00\x00\x00" +
    Bytes::make(104, 0xff)
  let want = b"\x01\xb0\x00\x00\x00\x00\x03\xe8\x00\x00\x03\xea" +
    b"\x63\x80\x7f\xff\x80\x00\x7f\xff\x00\x00\x00\x05" +
    Bytes::make(104, 0)
  let source = migration_source(10, 7, input, little=true)
  let out = @mseed.parse(migrate_record(source))
  assert_eq(out.payload, want)
  assert_eq(samples(out), [1000, 872, 999, 998, -31770, 997, 1002])
  assert_true(out.header == source.header)
}

///|
test "little-endian Steim-2 migration handles delayed data and packed selectors" {
  // The first frame has only X0, Xn and a special (control zero) word.
  let first = b"\x00\x00\x00\x00\x64\x00\x00\x00\x95\x01\x00\x00\xde\xad\xbe\xef" +
    Bytes::make(48, 0)
  let second = b"\x00\x00\x80\x1b\x2a\x01\x02\x03\x2e\x81\xff\xbf\x69\x01\x8f\x87" +
    Bytes::make(48, 0xff)
  let expected_first = b"\x00\x00\x00\x00\x00\x00\x00\x64\x00\x00\x01\x95\xde\xad\xbe\xef" +
    Bytes::make(48, 0)
  let expected_second = b"\x1b\x00\x00\x00\x2a\x01\x02\x03\xbf\xff\x81\x2e\x87\x8f\x01\x69" +
    Bytes::make(48, 0)
  let source = migration_source(11, 13, first + second, little=true)
  let out = @mseed.parse(migrate_record(source))
  assert_eq(out.payload, expected_first + expected_second)
  assert_eq(samples(out), [
    100, 101, 103, 106, 105, 407, 414, 406, 405, 405, 406, 412, 405,
  ])
}

///|
test "canonical Steim keeps complete original payload and authenticates Xn in either order" {
  for encoding in [10, 11] {
    let big = b"\x01\xc0\x00\x00\x00\x00\x00\x05\x00\x00\x00\x08\x63\x01\x02\xfe" +
      Bytes::make(112, 0xff)
    let source = migration_source(encoding, 3, big, little=false)
    let original = @mseed.make_v3(source.header, encoding, 3, big)
    assert_eq(migrate_record(source), original)
    assert_eq(migrate_record(@mseed.parse(original)), original)
    let le = b"\x00\x00\xc0\x01\x05\x00\x00\x00\x08\x00\x00\x00\x63\x01\x02\xfe" +
      Bytes::make(112, 0xff)
    let canonical_le = @mseed.parse(
      migrate_record({ ..source, little_endian: true, payload: le, }),
    )
    assert_eq(canonical_le.payload[12:16].to_owned(), b"\x63\x01\x02\xfe")
    for (little, data) in [(false, big), (true, le)] {
      let bad = Bytes::makei(data.length(), i => {
        if i == 10 {
          data[i] ^ 1
        } else {
          data[i]
        }
      })
      assert_true(
        migration_error({ ..source, little_endian: little, payload: bad, }).contains(
          "Xn",
        ),
      )
    }
  }
}

///|
test "legacy header-only migration preserves translated fields and canonicalizes its rate" {
  let source = migration_source(100, 0, b"", little=false)
  let wire = migrate_record(source)
  let out = @mseed.parse(wire)
  assert_true(out.header == { ..source.header, rate: 0.0, })
  assert_eq((out.encoding, out.sample_count, out.payload), (0, 0, b""))
  let signed_zero = @mseed.make_v3({ ..source.header, rate: -0.0, }, 0, 0, b"")
  assert_eq(migrate_record(@mseed.parse(signed_zero)), signed_zero)
}

///|
test "migration rejects absent counts, unsupported data and unrepresentable metadata" {
  let source = migration_source(4, 1, b"\x00\x00\x00\x00", little=true)
  for version in [2, 3] {
    assert_true(
      migration_error({ ..source, version, sample_count: 0, }).contains(
        "sample count",
      ),
    )
    assert_true(
      migration_error({ ..source, version, encoding: 100, }).contains("100"),
    )
    assert_true(
      !migration_error({ ..source, version, encoding: 5, }).is_empty(),
    )
  }
  assert_true(
    !migration_error({
      ..source,
      version: 3,
      payload: source.payload + b"\x00",
    }).is_empty(),
  )
  let rejected = migration_error({ ..source, unmapped_blockettes: [300, 2000], })
  assert_true(rejected.contains("300") && rejected.contains("2000"))
  assert_true(
    !migration_error({ ..source, version: 3, little_endian: false, }).is_empty(),
  )
  assert_true(!migration_error({ ..source, version: 4, }).is_empty())
}

///|
test "expanded legacy headers must fit with all retained Steim frames" {
  // The legacy record fits in 16 MiB with a 64-byte header. Its v3 source ID
  // and translated extra headers use more space.
  let frame = b"\x03\x00\x00\x00" + Bytes::make(60, 0)
  let source = migration_source(
    10,
    1,
    frame + Bytes::make(16_777_216 - 128, 0),
    little=false,
  )
  assert_true(migration_error(source).contains("16 MiB"))
}
