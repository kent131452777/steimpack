///|
/// ECMAScript's shortest round-trippable decimal, with the sign of zero kept.
extern "js" fn csv_number(value : Double) -> String =
  #| (value) => Object.is(value, -0) ? "-0" : String(value)

///|
fn csv_field(id : String) -> String {
  if id.contains_any(chars=",\"\r\n") {
    "\"" + id.replace_all(old="\"", new="\"\"") + "\""
  } else {
    id
  }
}

///|
#export_name("csvRows")
pub fn csv_rows(window : @wave.TimeWindow, data : Bytes) -> Iter[String] {
  let record = @mseed.parse(data) catch { e => fail(Show::to_string(e)) }
  let (first, end) = window.indices(record) catch {
    e => fail(Show::to_string(e))
  }
  if first == end {
    return Iter::empty()
  }
  let start = @wave.SampleTime::from_header(record.header)
  start.validate() catch {
    e => fail(Show::to_string(e))
  }
  let rate = record.header.rate
  fn label(index : Int32) -> @wave.SampleTime {
    if index == 0 {
      return start
    }
    @wave.time_at(start, rate, index.to_int64()) catch {
      e => fail(Show::to_string(e))
    }
  }
  // Monotone sample labels: validate the furthest reachable date before emitting any row.
  ignore(label(end - 1))
  let values = @wave.samples_f64_range(record, first, end) catch {
    e => fail(Show::to_string(e))
  }
  let source = csv_field(record.header.source_id)
  let mut pos = 0
  Iter(fn() {
    guard pos < values.length() else { return None }
    let chunk = StringBuilder()
    let count = (values.length() - pos).min(256)
    for _ in 0..<count {
      chunk.write_string(source)
      chunk.write_char(',')
      chunk.write_string(utc_string(label(first + pos)))
      chunk.write_char(',')
      chunk.write_string(csv_number(values[pos]))
      chunk.write_string("\r\n")
      pos += 1
    }
    Some(chunk.to_string())
  })
}

///|
#export_name("csvNext")
pub fn csv_next(rows : Iter[String]) -> String {
  rows.next().unwrap_or("")
}
