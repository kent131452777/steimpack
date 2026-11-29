///|
fn window_bound(text : String) -> @wave.SampleTime? {
  if text.is_empty() {
    return None
  }
  let json = @json.parse(text, reject_duplicate_keys=true) catch {
    e => fail(Show::to_string(e))
  }
  guard json is Object(fields) else { fail("expected a UTC bound object") }
  fn integer(key : String) -> Int32 {
    guard fields.get(key) is Some(value) else {
      fail("missing UTC bound field \{key}")
    }
    @json.from_json(value) catch {
      e => fail("invalid UTC bound field \{key}: " + Show::to_string(e))
    }
  }
  Some({
    year: integer("year"),
    day: integer("day"),
    hour: integer("hour"),
    minute: integer("minute"),
    second: integer("second"),
    nanosecond: integer("nanosecond"),
  })
}

///|
#export_name("createWindow")
pub fn create_window(
  from_json : String,
  until_json : String,
) -> @wave.TimeWindow {
  let from = window_bound(from_json)
  let until = window_bound(until_json)
  @wave.TimeWindow::new(from?, until?) catch {
    e => fail(Show::to_string(e))
  }
}

///|
#export_name("windowContainsRecord")
pub fn window_contains_record(window : @wave.TimeWindow, data : Bytes) -> Bool {
  let record = @mseed.parse(data) catch { e => fail(Show::to_string(e)) }
  window.contains_record(record) catch {
    e => fail(Show::to_string(e))
  }
}

///|
#export_name("windowSamples")
pub fn window_samples(
  window : @wave.TimeWindow,
  data : Bytes,
) -> FixedArray[Int32] {
  let record = @mseed.parse(data) catch { e => fail(Show::to_string(e)) }
  let (first, end) = window.indices(record) catch {
    e => fail(Show::to_string(e))
  }
  if first == end {
    return []
  }
  let clipped = @wave.samples_range(record, first, end) catch {
    e => fail(Show::to_string(e))
  }
  FixedArray::from_array(clipped)
}
