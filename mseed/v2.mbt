///|
priv struct LegacyLayout {
  header_little : Bool
  data_at : Int32
  mut size : Int32
  mut encoding : Int32
  mut data_little : Bool
  mut rate_hz : Double?
  mut quality : Int32?
  mut microseconds : Int32
  mut frames : Int32
  other_blockettes : Array[(Int32, Int32)]
}

///|
fn word(data : Bytes, offset : Int32, little : Bool) -> Int32 {
  let a = data[offset].to_int()
  let b = data[offset + 1].to_int()
  if little {
    a | (b << 8)
  } else {
    (a << 8) | b
  }
}

///|
fn long_word(data : Bytes, offset : Int32, little : Bool) -> UInt32 {
  let a = word(data, offset, little).reinterpret_as_uint()
  let b = word(data, offset + 2, little).reinterpret_as_uint()
  if little {
    a | (b << 16)
  } else {
    (a << 16) | b
  }
}

///|
fn signed_word(value : Int32) -> Int32 {
  if value >= 32768 {
    value - 65536
  } else {
    value
  }
}

///|
fn signed_byte(value : Byte) -> Int32 {
  let n = value.to_int()
  if n >= 128 {
    n - 256
  } else {
    n
  }
}

///|
// Most SEED records have only one possible day, fraction and blockette
// offset combination. A modern year provides additional endian evidence.
fn order_score(data : Bytes, little : Bool) -> Int32 {
  let year = word(data, 20, little)
  let day = word(data, 22, little)
  let data_at = word(data, 44, little)
  let first = word(data, 46, little)
  if day < 1 ||
    day > days_in_year(year) ||
    word(data, 28, little) > 9999 ||
    first < 48 ||
    (data_at != 0 && first + 4 > data_at) {
    -1
  } else if year >= 1900 && year <= 2500 {
    1
  } else {
    0
  }
}

///|
fn scan_v2(
  data : Bytes,
  framing_only~ : Bool,
) -> LegacyLayout? raise RecordError {
  for i in 0..<data.length().min(6) {
    let c = data[i]
    guard (c >= b'0' && c <= b'9') || c == b' ' || c == 0 else {
      raise BadHeader("invalid miniSEED 2 sequence number")
    }
  }
  if data.length() >= 7 {
    guard data[6] is (b'D' | b'R' | b'Q' | b'M') else {
      raise BadHeader("invalid miniSEED 2 data quality indicator")
    }
  }
  if data.length() >= 8 && data[7] != b' ' && data[7] != 0 {
    raise BadHeader("invalid miniSEED 2 reserved header byte")
  }
  if data.length() < 48 {
    return None
  }
  guard data[39] > 0 else { raise BadHeader("missing blockette 1000") }
  guard data[24] <= 23 && data[25] <= 59 && data[26] <= 60 else {
    raise BadHeader("invalid UTC start time")
  }
  let big = order_score(data, false)
  let little = order_score(data, true)
  guard big >= 0 || little >= 0 else {
    raise BadHeader("invalid miniSEED 2 date or blockette offset")
  }
  if big < 0 || little < 0 {
    return scan_blockettes(data, little > big, framing_only~)
  }
  // When both dates are possible, available blockette evidence outranks
  // the year heuristic. Some historic years byte-swap to a recent year.
  let preferred_little = little > big
  let first = Ok(scan_blockettes(data, preferred_little, framing_only~)) catch {
    e => Err(e)
  }
  if first is Ok(Some(layout)) {
    return Some(layout)
  }
  let other = Ok(scan_blockettes(data, !preferred_little, framing_only~)) catch {
    e => Err(e)
  }
  match (first, other) {
    (_, Ok(Some(layout))) => Some(layout)
    (Err(e), Err(_)) => raise e
    // Only parse() promises that the supplied bytes are a whole record. A
    // streaming prefix may simply end before the other chain's first blockette.
    (Err(e), _) if !framing_only => raise e
    _ => None
  }
}

///|
fn scan_blockettes(
  data : Bytes,
  little : Bool,
  framing_only~ : Bool,
) -> LegacyLayout? raise RecordError {
  let data_at = word(data, 44, little)
  let layout : LegacyLayout = {
    header_little: little,
    data_at,
    size: 0,
    encoding: 0,
    data_little: false,
    rate_hz: None,
    quality: None,
    microseconds: 0,
    frames: 0,
    other_blockettes: [],
  }
  let mut bound = if data_at == 0 { MAX_RECORD_BYTES } else { data_at }
  let mut at = word(data, 46, little)
  let count = data[39].to_int()
  for i in 0..<count {
    guard at >= 48 && at + 4 <= bound else {
      raise BadHeader("blockette offset outside header")
    }
    if at + 4 > data.length() {
      return None
    }
    let kind = word(data, at, little)
    let next = word(data, at + 2, little)
    let size = match kind {
      100 => 12
      200 => 52
      201 | 300 | 310 => 60
      320 => 64
      390 => 28
      395 => 16
      500 => 200
      1000 | 1001 => 8
      _ => 4
    }
    guard at + size <= bound else {
      raise BadHeader("blockette overlaps payload")
    }
    guard (i + 1 == count) == (next == 0) else {
      raise BadHeader("blockette count disagrees with next offset")
    }
    guard next == 0 || (next >= at + size && next + 4 <= bound) else {
      raise BadHeader("invalid next blockette offset")
    }
    // The length exponent is available before the final reserved byte.
    let needed = if framing_only && kind == 1000 { 7 } else { size }
    if at + needed > data.length() {
      return None
    }
    match kind {
      1000 => {
        guard layout.size == 0 else {
          raise BadHeader("duplicate blockette 1000")
        }
        let exp = data[at + 6].to_int()
        guard exp >= 7 && exp <= 24 else {
          raise BadLength("miniSEED 2 length is outside 128 bytes to 16 MiB")
        }
        let size = 1 << exp
        guard data_at <= size &&
          at + 8 <= size &&
          (next == 0 || next + 4 <= size) else {
          raise BadHeader("miniSEED 2 offsets exceed declared record length")
        }
        guard data[at + 5] <= 1 else {
          raise BadHeader("invalid blockette 1000 word order")
        }
        layout.size = size
        layout.encoding = data[at + 4].to_int()
        layout.data_little = data[at + 5] == 0
        if framing_only {
          return Some(layout)
        }
        bound = bound.min(size)
      }
      100 => {
        guard layout.rate_hz is None else {
          raise BadHeader("duplicate blockette 100")
        }
        let hz = legacy_float(data, at + 4, little)
        guard hz.is_finite() && hz >= 0.0 else {
          raise BadHeader("invalid blockette 100 sample rate")
        }
        layout.rate_hz = Some(hz)
      }
      1001 => {
        guard layout.quality is None else {
          raise BadHeader("duplicate blockette 1001")
        }
        let quality = data[at + 4].to_int()
        guard quality <= 100 else {
          raise BadHeader("invalid blockette 1001 timing quality")
        }
        layout.quality = Some(quality)
        layout.microseconds = signed_byte(data[at + 5])
        layout.frames = data[at + 7].to_int()
      }
      0 => raise BadHeader("invalid blockette type 0")
      _ => if !framing_only { layout.other_blockettes.push((kind, at)) }
    }
    at = next
  }
  guard layout.size > 0 else { raise BadHeader("missing blockette 1000") }
  Some(layout)
}

///|
fn legacy_payload(
  data : Bytes,
  layout : LegacyLayout,
  samples : Int32,
) -> Bytes raise RecordError {
  if layout.data_at == 0 {
    guard samples == 0 else {
      raise BadLength("nonzero sample count without a payload")
    }
    if layout.frames > 0 && layout.encoding is (10 | 11 | 19) {
      raise BadLength("compressed frames declared without a data section")
    }
    return b""
  }
  let available = data.length() - layout.data_at
  let length = match layout.encoding {
    0 if samples > 0 => samples
    1 => 2 * samples
    2 => 3 * samples
    3 | 4 => 4 * samples
    5 => 8 * samples
    10 | 11 | 19 => {
      let frames = if layout.frames > 0 {
        layout.frames
      } else {
        available / 64
      }
      guard frames > 0 || samples == 0 else {
        raise BadLength("incomplete Steim frame")
      }
      frames * 64
    }
    _ => available
  }
  guard length <= available else {
    raise BadLength("declared samples or frames exceed the payload")
  }
  // With zero samples, a nonzero data offset can still describe opaque data
  // or an unknown sample count. There is no safe boundary for removing padding.
  let end = if samples == 0 { data.length() } else { layout.data_at + length }
  data[layout.data_at:end].to_owned()
}

///|
fn parse_v2(data : Bytes) -> Record raise RecordError {
  guard scan_v2(data, framing_only=false) is Some(layout) else {
    raise BadLength("incomplete miniSEED 2 header or blockette chain")
  }
  guard data.length() == layout.size else {
    raise BadLength(
      "expected \{layout.size} bytes for one record, received \{data.length()}",
    )
  }
  let little = layout.header_little
  let samples = word(data, 30, little)
  let correction = long_word(data, 40, little).reinterpret_as_int()
  let header : Header = {
    source_id: seed_source(data),
    year: word(data, 20, little),
    day: word(data, 22, little),
    hour: data[24].to_int(),
    minute: data[25].to_int(),
    second: data[26].to_int(),
    nanosecond: word(data, 28, little) * 100_000,
    rate: legacy_rate(data, layout),
    flags: (data[36].to_int() & 1) |
    ((data[38].to_int() & 128) >> 6) |
    ((data[37].to_int() & 32) >> 3),
    publication: match data[6] {
      b'R' => 1
      b'D' => 2
      b'Q' => 3
      _ => 4
    },
    extra: b"",
  }
  let ticks = if (data[36].to_int() & 2) == 0 { correction } else { 0 }
  let (extra, unmapped) = legacy_extras(data, correction, layout, header)
  {
    header: adjust_legacy_time({ ..header, extra, }, ticks, layout.microseconds),
    version: 2,
    encoding: layout.encoding,
    sample_count: samples,
    little_endian: layout.data_little,
    payload: legacy_payload(data, layout, samples),
    byte_length: layout.size,
    unmapped_blockettes: unmapped,
  }
}
