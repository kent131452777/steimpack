///|
fn annotation_word(
  bytes : FixedArray[Byte],
  at : Int32,
  value : Int32,
  little : Bool,
) -> Unit {
  if little {
    bytes.unsafe_write_uint16_le(at, value.to_uint16())
  } else {
    bytes.unsafe_write_uint16_be(at, value.to_uint16())
  }
}

///|
fn annotation_long(
  bytes : FixedArray[Byte],
  at : Int32,
  value : UInt32,
  little : Bool,
) -> Unit {
  if little {
    bytes.unsafe_write_uint32_le(at, value)
  } else {
    bytes.unsafe_write_uint32_be(at, value)
  }
}

///|
fn annotation_record(parts : Array[Bytes], little~ : Bool = false) -> Bytes {
  let bytes : FixedArray[Byte] = FixedArray::make(1024, 0)
  bytes.blit_from_bytesview(0, b"000007D TEST   BHZXX")
  annotation_word(bytes, 20, 2024, little)
  annotation_word(bytes, 22, 60, little)
  bytes[36] = 4 // Event.Begin in the fixed header coexists with detections.
  bytes[39] = (parts.length() + 1).to_byte()
  annotation_word(bytes, 46, 48, little)
  annotation_word(bytes, 48, 1000, little)
  annotation_word(bytes, 50, 56, little)
  bytes[53] = 1
  bytes[54] = 10
  let mut at = 56
  for i, part in parts {
    bytes.blit_from_bytesview(at, part[:])
    if i + 1 < parts.length() {
      annotation_word(bytes, at + 2, at + part.length(), little)
    }
    at += part.length()
  }
  Bytes::from_array(bytes)
}

///|
fn detection(kind : Int32, flags : Byte, little~ : Bool = false) -> Bytes {
  let size = if kind == 200 { 52 } else { 60 }
  let b : FixedArray[Byte] = FixedArray::make(size, 0)
  annotation_word(b, 0, kind, little)
  annotation_long(b, 4, 0x42a00000U, little) // 80 counts
  annotation_long(b, 8, 0x3ec00000U, little) // 0.375 s
  annotation_long(b, 12, 0x41900000U, little) // 18 counts
  b[16] = flags
  annotation_word(b, 18, 2004, little)
  annotation_word(b, 20, 210, little)
  b[22] = 20
  b[23] = 28
  b[24] = 6
  annotation_word(b, 26, 1850, little)
  if kind == 201 {
    b.blit_from_bytesview(28, b"\x01\x03\x02\x01\x04\x00\x02\x00")
  }
  b.blit_from_bytesview(size - 24, b"PICK A                  ")
  Bytes::from_array(b)
}

///|
fn clock_exception(
  micros : Byte,
  model : Bytes,
  little~ : Bool = false,
) -> Bytes {
  let b : FixedArray[Byte] = FixedArray::make(200, 0)
  annotation_word(b, 0, 500, little)
  annotation_long(b, 4, 0x42400000U, little) // 48 percent
  annotation_word(b, 8, 2025, little)
  annotation_word(b, 10, 1, little)
  b[18] = micros
  b[19] = 0
  annotation_long(b, 20, 0xf0000000U, little)
  b.blit_from_bytesview(24, b"Missing         ")
  b.blit_from_bytesview(40, model[:])
  b.blit_from_bytesview(72, b"SNR=48,49")
  Bytes::from_array(b)
}

///|
test "generic and Murdock detections share an ordered FDSN array in either byte order" {
  let text =
    #|{"FDSN":{"Sequence":7,"DataQuality":"D","Event":{"Begin":true,"Detection":[
    #|{"Type":"GENERIC","SignalAmplitude":80,"SignalPeriod":0.375,"BackgroundEstimate":18,"Wave":"COMPRESSION","Units":"COUNTS","OnsetTime":"2004-07-28T20:28:06.185000Z","Detector":"PICK A"},
    #|{"Type":"GENERIC","SignalAmplitude":80,"SignalPeriod":0.375,"BackgroundEstimate":18,"Units":"DECONVOLVED","OnsetTime":"2004-07-28T20:28:06.185000Z","Detector":"PICK A"},
    #|{"Type":"MURDOCK","SignalAmplitude":80,"SignalPeriod":0.375,"BackgroundEstimate":18,"Wave":"DILATATION","OnsetTime":"2004-07-28T20:28:06.185000Z","MEDSNR":[1,3,2,1,4,0],"MEDLookback":2,"MEDPickAlgorithm":0,"Detector":"PICK A"}]}}}
  let wanted = @json.parse(text)
  for little in [false, true] {
    // In SEED 2.4 200 bit 2 means that bit 0 is undetermined, even when bit 0 is set.
    let bytes = annotation_record(
      [
        detection(200, 0, little~),
        detection(200, 7, little~),
        detection(201, 1, little~),
      ],
      little~,
    )
    let r = @mseed.parse(bytes)
    @test.assert_eq(r.unmapped_blockettes, [])
    @test.assert_eq(@json.parse(@utf8.decode(r.header.extra)), wanted)
  }
}

///|
test "clock exceptions preserve unsigned counts, zero quality, signed microseconds and a shared model" {
  let text =
    #|{"FDSN":{"Sequence":7,"DataQuality":"D","Event":{"Begin":true},"Clock":{"Model":"MODEL A"},"Time":{"Exception":[
    #|{"Time":"2024-12-31T23:59:59.999975Z","VCOCorrection":48,"ReceptionQuality":0,"Count":4026531840,"Type":"Missing","ClockStatus":"SNR=48,49"},
    #|{"Time":"2025-01-01T00:00:00.000004Z","VCOCorrection":48,"ReceptionQuality":0,"Count":4026531840,"Type":"Missing","ClockStatus":"SNR=48,49"}]}}}
  let wanted = @json.parse(text)
  for little in [false, true] {
    let bytes = annotation_record(
      [
        clock_exception(231, b"MODEL A ", little~),
        clock_exception(4, b"MODEL A", little~),
      ],
      little~,
    )
    let r = @mseed.parse(bytes)
    @test.assert_eq(r.unmapped_blockettes, [])
    @test.assert_eq(@json.parse(@utf8.decode(r.header.extra)), wanted)
    @test.assert_eq(
      (r.header.year, r.header.day, r.header.nanosecond),
      (2024, 60, 0),
    )
  }
}

///|
test "unrepresentable annotations remain unmapped in wire order and truncated bodies fail structurally" {
  let nonfinite = detection(200, 0).to_fixedarray()
  nonfinite.unsafe_write_uint32_be(4, 0x7fc00000U)
  let invalid_date = with_byte(detection(200, 0), 24, 61)
  let overflow = detection(201, 0).to_fixedarray()
  overflow.unsafe_write_uint16_be(26, 50000)
  let invalid_text = with_byte(clock_exception(0, b"MODEL A"), 41, 0xff)
  let parts = [
    Bytes::from_array(nonfinite),
    b"\x01\xa4\x00\x00",
    detection(201, 2),
    invalid_date,
    Bytes::from_array(overflow),
    clock_exception(0, b"MODEL A"),
    clock_exception(0, b"MODEL B"),
    invalid_text,
  ]
  let r = @mseed.parse(annotation_record(parts))
  @test.assert_eq(r.unmapped_blockettes, [200, 420, 201, 200, 201, 500, 500])
  for
    body in [
      detection(200, 0),
      detection(201, 0),
      clock_exception(0, b"MODEL A"),
    ] {
    let truncated = annotation_record([
      body[:body.length() - 1].to_owned(),
      b"\x01\xa4\x00\x00",
    ])
    assert_true(
      record_error(() => @mseed.parse(truncated)) is Some(@mseed.BadHeader(_)),
    )
    let last = annotation_record([body]).to_fixedarray()
    annotation_word(last, 44, 56 + body.length() - 1, false)
    assert_true(
      record_error(() => @mseed.parse(Bytes::from_array(last)))
      is Some(@mseed.BadHeader(_)),
    )
  }
}
