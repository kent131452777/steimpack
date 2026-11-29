///|
#export_name("createAvailability")
pub fn create_availability(tolerance_ns : Double) -> @timeline.Availability {
  guard tolerance_ns.is_finite() &&
    tolerance_ns >= 0.0 &&
    tolerance_ns <= 9007199254740991.0 &&
    tolerance_ns == tolerance_ns.trunc() else {
    fail(
      "availability tolerance must be a nonnegative safe integer in nanoseconds",
    )
  }
  @timeline.Availability::new(tolerance_ns=tolerance_ns.to_uint64())
}

///|
#export_name("availabilityStep")
pub fn availability_step(
  state : @timeline.Availability,
  data : Bytes,
) -> String {
  let record = @mseed.parse(data) catch { e => fail(Show::to_string(e)) }
  match state.step(record) {
    None => ""
    Some(reason) =>
      timeline_event(@timeline.Unassessed(record.header.source_id, reason)).stringify()
  }
}

///|
#export_name("availabilityFinish")
pub fn availability_finish(
  state : @timeline.Availability,
) -> Iter[@timeline.AvailabilitySpan] {
  state.finish()
}

///|
fn utc_string(time : @wave.SampleTime) -> String {
  let year = time.year
  let february = if year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) {
    29
  } else {
    28
  }
  let lengths = [31, february, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
  let mut month = 0
  let mut day = time.day
  while day > lengths[month] {
    day -= lengths[month]
    month += 1
  }
  fn pad(value : Int32, digits : Int32) -> String {
    value.to_string().pad_start(digits, '0')
  }
  "\{pad(year, 4)}-\{pad(month + 1, 2)}-\{pad(day, 2)}T\{pad(time.hour, 2)}:\{pad(time.minute, 2)}:\{pad(time.second, 2)}.\{pad(time.nanosecond, 9)}Z"
}

///|
#export_name("availabilityNext")
pub fn availability_next(spans : Iter[@timeline.AvailabilitySpan]) -> String {
  guard spans.next() is Some(span) else { return "" }
  let row : Json = {
    "kind": "span",
    "sourceId": Json::string(span.source_id),
    "start": Json::string(utc_string(span.start)),
    "endExclusive": Json::string(utc_string(span.end_exclusive)),
    "coveredNs": Json::string(span.covered_ns.to_string()),
    "bridgedNs": Json::string(span.bridged_ns.to_string()),
  }
  row.stringify()
}
