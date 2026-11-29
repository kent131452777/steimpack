///|
#export_name("createTimeline")
pub fn create_timeline(tolerance_ns : Double) -> @timeline.Tracker {
  guard tolerance_ns.is_finite() &&
    tolerance_ns >= 0.0 &&
    tolerance_ns <= 9007199254740991.0 &&
    tolerance_ns == tolerance_ns.trunc() else {
    fail("timeline tolerance must be a nonnegative safe integer in nanoseconds")
  }
  @timeline.Tracker::new(tolerance_ns=tolerance_ns.to_uint64())
}

///|
fn timeline_event(event : @timeline.Event) -> Json {
  let fields : Map[String, Json] = Map([])
  let (kind, id) = match event {
    Gap(id, ns) => {
      fields["deltaNs"] = Json::string(ns.to_string())
      ("gap", id)
    }
    Overlap(id, ns) => {
      fields["deltaNs"] = Json::string(ns.to_string())
      ("overlap", id)
    }
    RateChange(id, previous_rate~, sample_rate~) => {
      fields["previousRate"] = Json::number(previous_rate)
      fields["sampleRate"] = Json::number(sample_rate)
      ("rate_change", id)
    }
    Unassessed(id, reason) => {
      fields["reason"] = Json::string(reason)
      ("unassessed", id)
    }
  }
  fields["kind"] = Json::string(kind)
  fields["sourceId"] = Json::string(id)
  Json::object(fields)
}

///|
#export_name("timelineStep")
pub fn timeline_step(tracker : @timeline.Tracker, data : Bytes) -> String {
  let record = @mseed.parse(data) catch { e => fail(Show::to_string(e)) }
  Json::array(tracker.step(record).map(timeline_event)).stringify()
}
