///|
extern "js" fn host_error(message : String) -> Unit =
  #| (message) => { throw new Error(message); }

///|
fn[T] fail(message : String) -> T {
  host_error(message)
  abort("unreachable JavaScript exception")
}

///|
#export_name("checkSplitExtras")
pub fn check_split_extras(text : String) -> Unit {
  ignore(@json.parse(text, reject_duplicate_keys=true)) catch {
    e => fail("cannot split ambiguous extra headers: " + Show::to_string(e))
  }
}

///|
#export_name("recordLength")
pub fn record_length(data : Bytes) -> Int32 {
  let size = @mseed.record_length(data) catch { e => fail(Show::to_string(e)) }
  size.unwrap_or(0)
}

///|
#derive(@json.FromJson, @json.ToJson)
priv struct WireHeader {
  sourceId : String
  year : Int32
  day : Int32
  hour : Int32
  minute : Int32
  second : Int32
  nanosecond : Int32
  sampleRate : Double
  flags : Int32
  publicationVersion : Int32
  extraHeaders : String
}

///|
fn from_header(h : @mseed.Header) -> WireHeader {
  {
    sourceId: h.source_id,
    year: h.year,
    day: h.day,
    hour: h.hour,
    minute: h.minute,
    second: h.second,
    nanosecond: h.nanosecond,
    sampleRate: h.rate,
    flags: h.flags,
    publicationVersion: h.publication,
    extraHeaders: @utf8.decode(h.extra) catch {
      _ => fail("invalid UTF-8 in extra headers")
    },
  }
}

///|
fn to_header(text : String) -> @mseed.Header {
  let j = @json.parse(text) catch { e => fail(Show::to_string(e)) }
  let w : WireHeader = @json.from_json(j) catch {
    e => fail(Show::to_string(e))
  }
  {
    source_id: w.sourceId,
    year: w.year,
    day: w.day,
    hour: w.hour,
    minute: w.minute,
    second: w.second,
    nanosecond: w.nanosecond,
    rate: w.sampleRate,
    flags: w.flags,
    publication: w.publicationVersion,
    extra: @utf8.encode(w.extraHeaders),
  }
}

///|
#export_name("headerJson")
pub fn header_json(data : Bytes) -> String {
  let r = @mseed.parse(data) catch { e => fail(Show::to_string(e)) }
  let meta = @json.to_json(from_header(r.header))
  guard meta is Object(fields) else { fail("invalid header representation") }
  fields["version"] = @json.to_json(r.version)
  fields["encoding"] = @json.to_json(r.encoding)
  fields["sampleCount"] = @json.to_json(r.sample_count)
  fields["unmappedBlockettes"] = @json.to_json(r.unmapped_blockettes)
  meta.stringify()
}

///|
#export_name("unpack")
pub fn unpack(data : Bytes) -> FixedArray[Int32] {
  let r = @mseed.parse(data) catch { e => fail(Show::to_string(e)) }
  let a = @wave.samples(r) catch { e => fail(Show::to_string(e)) }
  FixedArray::from_array(a)
}

///|
#export_name("advanceHeader")
pub fn advance_header(text : String, index : Double) -> String {
  guard index.is_finite() &&
    index >= 0 &&
    index <= 9007199254740991.0 &&
    index == index.trunc() else {
    fail("sample index must be a nonnegative safe integer")
  }
  let h = @wave.advance_header(to_header(text), index.to_int64()) catch {
    e => fail(Show::to_string(e))
  }
  @json.to_json(from_header(h)).stringify()
}

///|
#export_name("pack")
pub fn pack(
  a : FixedArray[Int32],
  offset : Int32,
  frames : Int32,
  encoding : Int32,
  text : String,
) -> Bytes {
  guard offset >= 0 && offset <= a.length() else {
    fail("sample offset outside input")
  }
  let format = match encoding {
    10 => @codec.Steim1
    11 => @codec.Steim2
    _ => fail("expected Steim encoding 10 or 11")
  }
  let (out, _) = @wave.pack_record(
    to_header(text),
    format,
    a[offset:],
    max_frames=frames,
  ) catch {
    e => fail(Show::to_string(e))
  }
  out
}
