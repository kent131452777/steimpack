///|
/// Assemble independently decodable records, then consume them just as a file reader would.
fn example() -> Unit raise {
  let header : @mseed.Header = {
    source_id: "FDSN:XX_TEST__B_H_Z",
    year: 2024,
    day: 60,
    hour: 23,
    minute: 59,
    second: 59,
    nanosecond: 900000000,
    rate: 20.0,
    flags: 0,
    publication: 1,
    extra: b"",
  }
  let original = [120, 121, 119, 700000000, 700000003]
  let mut at = 0
  let collected = []
  while at < original.length() {
    let start = @wave.advance_header(header, at.to_int64())
    let (bytes, used) = @wave.pack_record(
      start,
      @codec.Steim2,
      original[at:],
      max_frames=1,
    )
    let record = @mseed.parse(bytes)
    collected.append(@wave.samples(record))
    println(
      "\{record.header.source_id} day \{start.day}, second \{start.second}, ns \{start.nanosecond}: \{used} samples",
    )
    at += used
  }
  guard original == collected else { abort("round trip differs") }
}

///|
fn main {
  example() catch {
    e => abort(e.to_string())
  }
}
