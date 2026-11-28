///|
fn v3_length(prefix : Bytes) -> Int32 raise RecordError {
  guard prefix[33:] is [sid, u16le(extra), u32le(payload), ..] else {
    raise BadLength("incomplete miniSEED 3 length fields")
  }
  let headers = 40 + sid.to_int() + extra.reinterpret_as_int()
  guard payload <= (MAX_RECORD_BYTES - headers).reinterpret_as_uint() else {
    raise BadLength("record exceeds the 16 MiB limit")
  }
  headers + payload.reinterpret_as_int()
}

///|
fn validate_v3(
  header : Header,
  sid : BytesView,
  encoding : Int32,
  samples : Int32,
  payload_size : Int32,
) -> Unit raise RecordError {
  validate_time(header)
  guard !sid.is_empty() &&
    sid.length() <= 255 &&
    sid.iter().all(c => c >= 0x20 && c <= 0x7e) else {
    raise BadHeader("source identifier must be 1 to 255 printable ASCII bytes")
  }
  guard header.rate.is_finite() else {
    raise BadHeader("sample rate must be finite")
  }
  guard encoding >= 0 &&
    encoding <= 255 &&
    header.flags >= 0 &&
    header.flags <= 255 &&
    header.publication >= 0 &&
    header.publication <= 255 else {
    raise BadHeader("encoding, flags and publication must fit in one byte")
  }
  guard samples >= 0 else {
    raise BadHeader("sample count exceeds the signed Int range")
  }
  if payload_size == 0 && (samples != 0 || encoding != 0 || header.rate != 0.0) {
    raise BadHeader(
      "a header-only record must have zero samples, encoding and rate",
    )
  }
  guard header.extra.length() <= 65535 else {
    raise BadLength("extra headers exceed 65535 bytes")
  }
  if !header.extra.is_empty() {
    let json = @json.parse(@utf8.decode(header.extra)) catch {
      _ => raise BadHeader("extra headers must be valid UTF-8 JSON")
    }
    guard json is Object(_) else {
      raise BadHeader("extra headers must be a JSON object")
    }
  }
}

///|
fn parse_v3(data : Bytes) -> Record raise RecordError {
  guard data[3:]
    is [
      flags,
      u32le(nanos),
      u16le(year),
      u16le(day),
      hour,
      minute,
      second,
      encoding,
      u64le(rate_bits),
      u32le(count),
      u32le(stored_crc),
      publication,
      id_length,
      u16le(extra_length),
      u32le(_),
      ..,
    ] else {
    raise BadLength("incomplete miniSEED 3 fixed header")
  }
  let actual_crc = record_crc(data[:40], [data[40:]])
  guard stored_crc == actual_crc else {
    raise BadChecksum(stored_crc, actual_crc)
  }
  let id_end = 40 + id_length.to_int()
  let extra_end = id_end + extra_length.reinterpret_as_int()
  let sid = data[40:id_end]
  let source_id = @utf8.decode(sid) catch {
    _ => raise BadHeader("invalid source identifier")
  }
  let header : Header = {
    source_id,
    year: year.reinterpret_as_int(),
    day: day.reinterpret_as_int(),
    hour: hour.to_int(),
    minute: minute.to_int(),
    second: second.to_int(),
    nanosecond: nanos.reinterpret_as_int(),
    rate: rate_bits.reinterpret_as_double(),
    flags: flags.to_int(),
    publication: publication.to_int(),
    extra: data[id_end:extra_end].to_owned(),
  }
  validate_v3(
    header,
    sid,
    encoding.to_int(),
    count.reinterpret_as_int(),
    data.length() - extra_end,
  )
  {
    header,
    version: 3,
    encoding: encoding.to_int(),
    sample_count: count.reinterpret_as_int(),
    little_endian: encoding != 10 && encoding != 11 && encoding != 19,
    payload: data[extra_end:].to_owned(),
    byte_length: data.length(),
    unmapped_blockettes: [],
  }
}

///|
/// Builds one miniSEED 3 record from an already encoded payload and computes
/// its CRC-32C. JSON extra header bytes are preserved exactly.
pub fn make_v3(
  header : Header,
  encoding : Int32,
  sample_count : Int32,
  payload : Bytes,
) -> Bytes raise RecordError {
  guard header.source_id.length() <= 255 else {
    raise BadLength("source identifier exceeds 255 bytes")
  }
  let sid = @utf8.encode(header.source_id)
  validate_v3(header, sid, encoding, sample_count, payload.length())
  let extra_at = 40 + sid.length()
  let data_at = extra_at + header.extra.length()
  guard payload.length() <= MAX_RECORD_BYTES - data_at else {
    raise BadLength("record exceeds the 16 MiB limit")
  }
  let out : FixedArray[Byte] = FixedArray::make(data_at + payload.length(), 0)
  out[0] = b'M'
  out[1] = b'S'
  out[2] = 3
  out[3] = header.flags.to_byte()
  out.unsafe_write_uint32_le(4, header.nanosecond.reinterpret_as_uint())
  out.unsafe_write_uint16_le(8, header.year.to_uint16())
  out.unsafe_write_uint16_le(10, header.day.to_uint16())
  out[12] = header.hour.to_byte()
  out[13] = header.minute.to_byte()
  out[14] = header.second.to_byte()
  out[15] = encoding.to_byte()
  out.unsafe_write_uint64_le(16, header.rate.reinterpret_as_uint64())
  out.unsafe_write_uint32_le(24, sample_count.reinterpret_as_uint())
  out[32] = header.publication.to_byte()
  out[33] = sid.length().to_byte()
  out.unsafe_write_uint16_le(34, header.extra.length().to_uint16())
  out.unsafe_write_uint32_le(36, payload.length().reinterpret_as_uint())
  let checksum = record_crc(Bytes::from_array(out[:40]), [
    sid,
    header.extra,
    payload,
  ])
  out.unsafe_write_uint32_le(28, checksum)
  out.blit_from_bytesview(40, sid)
  out.blit_from_bytesview(extra_at, header.extra)
  out.blit_from_bytesview(data_at, payload)
  Bytes::from_array(out)
}
