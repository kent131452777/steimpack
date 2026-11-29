///|
const USAGE = "Usage: steimcheck [--headers-only] [FILE|-]\n"

///|
priv struct Totals {
  mut records : Int64
  mut samples : Int64
  mut bytes : Int64
}

///|
async fn read_record(input : &@io.BinaryReader) -> @mseed.Record? {
  guard input.peek() is Some(first) else { return None }
  let mut eof = false
  for prefix = first[:first.length().min(64)] {
    if @mseed.record_length(prefix.to_owned()) is Some(size) {
      return Some(@mseed.parse(input.read_exactly(size)))
    }
    guard !eof else { raise @io.ReaderError::UnexpectedEof }
    // Both formats can reject an invalid signature within the first eight
    // bytes, even when a pipe sends them separately and stays open.
    let n = prefix.length()
    let next = if n < 8 {
      n + 1
    } else if n < 40 {
      40
    } else if n < 48 {
      48
    } else if n < 64 {
      64
    } else if n < 16_777_216 {
      // Legacy blockette 1000 can follow other blockettes in a larger record.
      n * 2
    } else {
      raise @mseed.BadLength("record header exceeds the 16 MiB limit")
    }
    let more = input.peek_exactly(next) catch {
      UnexpectedEof => {
        // The reader keeps a short trailing prefix. Its signature or
        // blockette chain can already identify a specific format error.
        eof = true
        input.peek().unwrap_or(b"")
      }
      e => raise e
    }
    continue more
  }
}

///|
async fn check(
  input : &@io.BinaryReader,
  headers_only : Bool,
  totals : Totals,
) -> Unit {
  while read_record(input) is Some(record) {
    if !headers_only {
      @wave.verify_samples(record)
    }
    totals.records += 1L
    totals.samples += record.sample_count.to_int64()
    totals.bytes += record.byte_length.to_int64()
  }
}

///|
async fn main {
  let (headers_only, operands) = match @env.args()[1:] {
    ["--help"] => {
      @stdio.stdout.text.write(
        USAGE +
        "Read a miniSEED archive from FILE or standard input (default).\n" +
        "Use --headers-only to check framing, headers and v3 CRCs while skipping waveform validation.\n",
      )
      return
    }
    ["--headers-only", .. rest] => (true, rest)
    args => (false, args)
  }
  let path = match operands {
    [] | ["-"] => "-"
    [path] if !path.has_prefix("-") => path
    _ => {
      @stdio.stderr.text.write(USAGE)
      @env.exit(2)
    }
  }
  let totals : Totals = { records: 0L, samples: 0L, bytes: 0L, }
  try {
    if path == "-" {
      check(@stdio.stdin, headers_only, totals)
    } else {
      let file = @fs.open(path, mode=ReadOnly)
      defer file.close()
      check(file, headers_only, totals)
    }
  } catch {
    err => {
      let reason = match err {
        @io.ReaderError::UnexpectedEof => "truncated miniSEED record"
        @mseed.RecordError::_ as e => Show::to_string(e)
        @wave.WaveformError::_ as e => Show::to_string(e)
        e => e.to_string()
      }
      @stdio.stderr.text.write(
        "steimcheck: \{path}, byte \{totals.bytes}: \{reason}\n",
      )
      @env.exit(1)
    }
  }
  let mode = if headers_only { "headers" } else { "waveform" }
  @stdio.stdout.text.write(
    "{\"records\":\{totals.records},\"samples\":\{totals.samples},\"bytes\":\{totals.bytes},\"mode\":\"\{mode}\"}\n",
  )
}
