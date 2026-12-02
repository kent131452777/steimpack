///|
// SEED's fixed-width ASCII fields can have trailing spaces or NUL padding.
// Embedded control bytes cannot be translated to a description losslessly.
fn annotation_text(bytes : BytesView) -> String? {
  let mut end = bytes.length()
  while end > 0 && bytes[end - 1] is (b' ' | 0) {
    end -= 1
  }
  let text = bytes[:end]
  guard text.iter().all(c => c >= 0x20 && c <= 0x7e) else { return None }
  Some(@utf8.decode_lossy(text))
}

///|
fn annotation_time(
  data : Bytes,
  at : Int32,
  little : Bool,
  header : Header,
  micros~ : Int32 = 0,
) -> String? {
  let fraction = word(data, at + 8, little)
  guard fraction < 10000 else { return None }
  let raw : Header = {
    ..header,
    year: word(data, at, little),
    day: word(data, at + 2, little),
    hour: data[at + 4].to_int(),
    minute: data[at + 5].to_int(),
    second: data[at + 6].to_int(),
    nanosecond: fraction * 100_000,
  }
  let t = adjust_legacy_time(raw, 0, micros) catch { _ => return None }
  guard t.year >= 1 && t.year <= 9999 else { return None }
  let feb = if days_in_year(t.year) == 366 { 29 } else { 28 }
  let lengths = [31, feb, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
  let mut day = t.day
  let mut month = 1
  while day > lengths[month - 1] {
    day -= lengths[month - 1]
    month += 1
  }
  let pad = (n : Int32, width : Int32) => n.to_string().pad_start(width, '0')
  Some(
    "\{pad(t.year, 4)}-\{pad(month, 2)}-\{pad(day, 2)}T" +
    "\{pad(t.hour, 2)}:\{pad(t.minute, 2)}:\{pad(t.second, 2)}." +
    "\{pad(t.nanosecond / 1000, 6)}Z",
  )
}

///|
fn legacy_float(data : Bytes, at : Int32, little : Bool) -> Double {
  Float::reinterpret_from_uint(long_word(data, at, little)).to_double()
}

///|
fn event_detection(
  data : Bytes,
  at : Int32,
  kind : Int32,
  little : Bool,
  header : Header,
) -> Json? {
  let generic = kind == 200
  let flags = data[at + 16].to_int()
  let amplitude = legacy_float(data, at + 4, little)
  let period = legacy_float(data, at + 8, little)
  let background = legacy_float(data, at + 12, little)
  guard amplitude.is_finite() &&
    period.is_finite() &&
    background.is_finite() &&
    flags <= (if generic { 7 } else { 1 }) &&
    data[at + 17] == 0 else {
    return None
  }
  guard annotation_time(data, at + 18, little, header) is Some(onset) else {
    return None
  }
  let name_at = at + (if generic { 28 } else { 36 })
  guard annotation_text(data[name_at:name_at + 24]) is Some(name) else {
    return None
  }
  let fields : Map[String, Json] = {
    "Type": Json::string(if generic { "GENERIC" } else { "MURDOCK" }),
    "SignalAmplitude": Json::number(amplitude),
    "SignalPeriod": Json::number(period),
    "BackgroundEstimate": Json::number(background),
    "OnsetTime": Json::string(onset),
  }
  if !name.is_empty() {
    fields["Detector"] = Json::string(name)
  }
  // SEED 2.4 blockette 200, field 6: bit 2 marks polarity undetermined.
  if (flags & 4) == 0 {
    fields["Wave"] = Json::string(
      if (flags & 1) == 0 {
        "COMPRESSION"
      } else {
        "DILATATION"
      },
    )
  }
  if generic {
    fields["Units"] = Json::string(
      if (flags & 2) == 0 {
        "COUNTS"
      } else {
        "DECONVOLVED"
      },
    )
  } else {
    let lookback = data[at + 34].to_int()
    let pick = data[at + 35].to_int()
    guard lookback <= 2 && pick <= 1 else { return None }
    fields["MEDSNR"] = Json::array(
      Array::makei(6, i => Json::number(data[at + 28 + i].to_int().to_double())),
    )
    fields["MEDLookback"] = Json::number(lookback.to_double())
    fields["MEDPickAlgorithm"] = Json::number(pick.to_double())
  }
  Some(Json::object(fields))
}

///|
fn timing_exception(
  data : Bytes,
  at : Int32,
  little : Bool,
  header : Header,
) -> (Json, String)? {
  let vco = legacy_float(data, at + 4, little)
  let quality = data[at + 19].to_int()
  guard vco.is_finite() && vco >= 0.0 && vco <= 100.0 && quality <= 100 else {
    return None
  }
  guard annotation_time(
      data,
      at + 8,
      little,
      header,
      micros=signed_byte(data[at + 18]),
    )
    is Some(time) &&
    annotation_text(data[at + 24:at + 40]) is Some(kind) &&
    annotation_text(data[at + 40:at + 72]) is Some(model) &&
    annotation_text(data[at + 72:at + 200]) is Some(status) else {
    return None
  }
  let fields : Map[String, Json] = {
    "Time": Json::string(time),
    "VCOCorrection": Json::number(vco),
    "ReceptionQuality": Json::number(quality.to_double()),
    "Count": Json::number(long_word(data, at + 20, little).to_double()),
  }
  if !kind.is_empty() {
    fields["Type"] = Json::string(kind)
  }
  if !status.is_empty() {
    fields["ClockStatus"] = Json::string(status)
  }
  Some((Json::object(fields), model))
}

///|
fn add_legacy_annotations(
  data : Bytes,
  layout : LegacyLayout,
  header : Header,
  fdsn : Map[String, Json],
  time : Map[String, Json],
  event : Map[String, Json],
) -> Array[Int32] {
  let unmapped = []
  if layout.other_blockettes.is_empty() {
    return unmapped
  }
  let detections = []
  let calibrations = []
  let exceptions = []
  let mut clock_model = ""
  for entry in layout.other_blockettes {
    let (kind, at) = entry
    match kind {
      200 | 201 =>
        match event_detection(data, at, kind, layout.header_little, header) {
          Some(value) => detections.push(value)
          None => unmapped.push(kind)
        }
      300 | 310 | 320 | 390 | 395 =>
        match calibration_entry(data, at, kind, layout.header_little, header) {
          Some(value) => calibrations.push(value)
          None => unmapped.push(kind)
        }
      500 =>
        match timing_exception(data, at, layout.header_little, header) {
          Some((value, model)) if model.is_empty() ||
            clock_model.is_empty() ||
            model == clock_model => {
            exceptions.push(value)
            if !model.is_empty() {
              clock_model = model
            }
          }
          _ => unmapped.push(kind)
        }
      _ => unmapped.push(kind)
    }
  }
  if !detections.is_empty() {
    event["Detection"] = Json::array(detections)
  }
  if !calibrations.is_empty() {
    fdsn["Calibration"] = Json::object({ "Sequence": Json::array(calibrations) })
  }
  if !exceptions.is_empty() {
    time["Exception"] = Json::array(exceptions)
  }
  if !clock_model.is_empty() {
    fdsn["Clock"] = Json::object({ "Model": Json::string(clock_model) })
  }
  unmapped
}
