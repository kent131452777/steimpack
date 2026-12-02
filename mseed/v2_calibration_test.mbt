///|
fn calibration_blockette(
  kind : Int32,
  flags : Byte,
  little~ : Bool = false,
) -> Bytes {
  let size = match kind {
    300 | 310 => 60
    320 => 64
    390 => 28
    _ => 16
  }
  let b : FixedArray[Byte] = FixedArray::make(size, 0)
  annotation_word(b, 0, kind, little)
  if kind == 395 {
    annotation_word(b, 4, 2017, little)
    annotation_word(b, 6, 1, little)
    annotation_word(b, 12, 1, little)
    return Bytes::from_array(b)
  }
  annotation_word(b, 4, 2016, little)
  annotation_word(b, 6, 366, little)
  b[8] = 23
  b[9] = 59
  b[10] = 60
  annotation_word(b, 12, 2001, little)
  b[15] = flags
  annotation_long(b, 16, 0xf0000001U, little) // 402653.1841 seconds
  let amplitude_at = match kind {
    300 => {
      b[14] = 255
      annotation_long(b, 20, 10001U, little)
      24
    }
    310 => {
      annotation_long(b, 20, 0x3e000000U, little) // 0.125 s
      24
    }
    _ => 20
  }
  annotation_long(b, amplitude_at, 0xc1c40000U, little) // -24.5
  b.blit_from_bytesview(amplitude_at + 4, b"EC0")
  if kind != 390 {
    annotation_long(b, amplitude_at + 8, 0xfffffffeU, little)
    b.blit_from_bytesview(amplitude_at + 12, b"Capacitive  ")
    b.blit_from_bytesview(amplitude_at + 24, b"3dB@10Hz")
  }
  if kind == 320 {
    b.blit_from_bytesview(56, b"Red")
  }
  Bytes::from_array(b)
}

///|
fn calibration_sequence(
  parts : Array[Bytes],
  little~ : Bool = false,
) -> Array[Json] raise {
  let r = @mseed.parse(annotation_record(parts, little~))
  @test.assert_eq(r.unmapped_blockettes, [])
  let json = @json.parse(@utf8.decode(r.header.extra))
  guard json is Object(root) &&
    root.get("FDSN") is Some(Object(fdsn)) &&
    fdsn.get("Calibration") is Some(Object(calibration)) &&
    calibration.get("Sequence") is Some(Array(sequence)) else {
    fail("missing FDSN.Calibration.Sequence")
  }
  sequence
}

///|
test "calibration blockettes preserve wire order and physical values in both byte orders" {
  let expected =
    #|[
    #|{"EndTime":"2017-01-01T00:00:00.000100Z"},
    #|{"Type":"STEP","BeginTime":"2016-12-31T23:59:60.200100Z","Steps":255,"StepFirstPulsePositive":true,"StepAlternateSign":true,"Trigger":"AUTOMATIC","Continued":true,"Duration":402653.1841,"StepBetween":1.0001,"Amplitude":-24.5,"InputChannel":"EC0","ReferenceAmplitude":4294967294,"Coupling":"Capacitive","Rolloff":"3dB@10Hz"},
    #|{"Type":"SINE","BeginTime":"2016-12-31T23:59:60.200100Z","Trigger":"MANUAL","Continued":false,"Duration":402653.1841,"SinePeriod":0.125,"AmplitudeRange":"PEAKTOPEAK","Amplitude":-24.5,"InputChannel":"EC0","ReferenceAmplitude":4294967294,"Coupling":"Capacitive","Rolloff":"3dB@10Hz"},
    #|{"Type":"PSEUDORANDOM","BeginTime":"2016-12-31T23:59:60.200100Z","Trigger":"MANUAL","Continued":true,"Duration":402653.1841,"AmplitudeRange":"RANDOM","Amplitude":-24.5,"InputChannel":"EC0","ReferenceAmplitude":4294967294,"Coupling":"Capacitive","Rolloff":"3dB@10Hz","Noise":"Red"},
    #|{"Type":"GENERIC","BeginTime":"2016-12-31T23:59:60.200100Z","Trigger":"AUTOMATIC","Continued":false,"Duration":402653.1841,"Amplitude":-24.5,"InputChannel":"EC0"},
    #|{"EndTime":"2017-01-01T00:00:00.000100Z"}]
  for little in [false, true] {
    let abort = calibration_blockette(395, 0, little~)
    let sequence = calibration_sequence(
      [
        abort,
        calibration_blockette(300, 15, little~),
        calibration_blockette(310, 16, little~),
        calibration_blockette(320, 24, little~),
        calibration_blockette(390, 4, little~),
        abort,
      ],
      little~,
    )
    @test.assert_eq(Json::array(sequence), @json.parse(expected))
    @test.assert_eq(
      Json::array(calibration_sequence([abort], little~)),
      @json.parse("[{\"EndTime\":\"2017-01-01T00:00:00.000100Z\"}]"),
    )
  }
}

///|
test "encoded zero and false values are distinguished from absent calibration fields" {
  let blank = calibration_blockette(300, 0).to_fixedarray()
  for i in 14..<blank.length() {
    blank[i] = 0
  }
  let seq = calibration_sequence([
    Bytes::from_array(blank),
    calibration_blockette(310, 32),
    calibration_blockette(310, 64),
    calibration_blockette(320, 4),
  ])
  let zero_step =
    #|{"Type":"STEP","BeginTime":"2016-12-31T23:59:60.200100Z","Steps":0,"StepFirstPulsePositive":false,"StepAlternateSign":false,"Trigger":"MANUAL","Continued":false,"Duration":0,"StepBetween":0,"Amplitude":0,"ReferenceAmplitude":0}
  @test.assert_eq(seq[0], @json.parse(zero_step))
  for
    i, expected in [
      Some(Json::string("ZEROTOPEAK")),
      Some(Json::string("RMS")),
      None,
    ] {
    guard seq[i + 1] is Object(fields) else {
      fail("expected calibration fields")
    }
    @test.assert_eq(fields.get("AmplitudeRange"), expected)
  }
}

///|
test "unrepresentable calibration metadata retains blockette IDs and skips partial annotations" {
  let step = calibration_blockette(300, 0)
  let sine = calibration_blockette(310, 16)
  let random = calibration_blockette(320, 16)
  let generic = calibration_blockette(390, 0)
  let abort = calibration_blockette(395, 0)
  let nan = sine.to_fixedarray()
  annotation_long(nan, 20, 0x7fc00000U, false)
  let inf = random.to_fixedarray()
  annotation_long(inf, 20, 0xff800000U, false)
  let empty_channel = (part : Bytes) => {
    let b = part.to_fixedarray()
    b.blit_from_bytesview(24, b"   ")
    Bytes::from_array(b)
  }
  let mixed = @mseed.parse(
    annotation_record([
      generic,
      with_byte(step, 15, 16), // reserved flag
      with_byte(step, 31, 1), // reserved byte after the input channel
      with_byte(sine, 15, 0), // exactly one range is required for a sine
      with_byte(sine, 15, 48),
      with_byte(sine, 14, 1), // reserved byte before the flags
      Bytes::from_array(nan),
      Bytes::from_array(inf),
      empty_channel(random), // random amplitudes require a calibration input
      with_byte(random, 56, 0xff), // noise description
      empty_channel(generic), // the generic input must be specified
      with_byte(generic, 6, 4), // day exceeds 366
      with_byte(generic, 25, 0), // embedded NUL in the input channel
      with_byte(abort, 14, 1),
      with_byte(abort, 15, 1),
      b"\x01\xa4\x00\x00",
      abort,
    ]),
  )
  @test.assert_eq(mixed.unmapped_blockettes, [
    300, 300, 310, 310, 310, 310, 320, 320, 320, 390, 390, 390, 395, 395, 420,
  ])
  @test.assert_eq(
    mixed.header.extra,
    @mseed.parse(annotation_record([generic, abort])).header.extra,
  )
}

///|
test "truncated calibration bodies cannot overlap the next blockette or payload" {
  for kind in [300, 310, 320, 390, 395] {
    let body = calibration_blockette(kind, 16)
    let truncated = body[:body.length() - 1].to_owned()
    let following = annotation_record([truncated, b"\x01\xa4\x00\x00"])
    assert_true(
      record_error(() => @mseed.parse(following)) is Some(@mseed.BadHeader(_)),
    )
    let last = annotation_record([body]).to_fixedarray()
    annotation_word(last, 44, 56 + truncated.length(), false)
    assert_true(
      record_error(() => @mseed.parse(Bytes::from_array(last)))
      is Some(@mseed.BadHeader(_)),
    )
  }
}
