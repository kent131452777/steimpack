"""Install an exact public MoonCakes version into an empty native consumer."""
import argparse
from pathlib import Path
import re
import subprocess
import tempfile


PACKAGE = "kent131452777/steimpack"
IMPORTS = """import {
  "kent131452777/steimpack" @wave,
  "kent131452777/steimpack/codec",
  "kent131452777/steimpack/mseed",
  "kent131452777/steimpack/timeline",
}

pkgtype(kind: "executable")
"""
CONSUMER = """///|
fn exercise() -> Unit raise {
  let header : @mseed.Header = {
    source_id: "FDSN:XX_TEST__B_H_Z",
    year: 2024, day: 60, hour: 0, minute: 0, second: 0, nanosecond: 0,
    rate: 20.0, flags: 0, publication: 1, extra: b"",
  }
  let input = [3, -4, 81]
  let (bytes, count) = @wave.pack_record(header, @codec.Steim2, input[:], max_frames=1)
  let record = @mseed.parse(bytes)
  @wave.verify_samples(record)
  guard count == 3 && @wave.samples(record) == input else { abort("wrong waveform") }
  let ieee = @mseed.make_v3(header, 4, 2, b"\\x00\\x00\\xa0\\xbf\\x00\\x00\\x00\\x80")
  let floating = @mseed.parse(ieee)
  @wave.verify_samples(floating)
  guard @wave.samples_f64(floating)[0] == -1.25 &&
    @wave.samples_f64_range(floating, 1, 2)[0].reinterpret_as_uint64() == 0x8000000000000000UL &&
    @wave.migrate_record(floating) == ieee else { abort("floating point round trip") }
  let from = @wave.time_at(@wave.SampleTime::from_header(header), 20.0, 1L)
  let until = @wave.time_at(@wave.SampleTime::from_header(header), 20.0, 2L)
  let window = @wave.TimeWindow::new(from~, until~)
  let (first, end) = window.indices(record)
  guard window.contains_record(record) && @wave.samples_range(record, first, end) == [-4] else {
    abort("wrong UTC window")
  }
  let inventory = @timeline.Availability::new()
  ignore(inventory.step(record))
  ignore(inventory.step(record))
  match inventory.finish().to_array() {
    [span] if span.covered_ns == 150000000N && span.bridged_ns == 0N => ()
    _ => abort("wrong coverage for a duplicate")
  }
  let tracker = @timeline.Tracker::new()
  guard tracker.step(record).is_empty() else { abort("unexpected timeline event") }
  match tracker.step(record) {
    [Overlap(_, ns)] if ns == -150000000N => println("verified public codec, UTC window and coverage")
    _ => abort("missing exact overlap")
  }
}

///|
fn main {
  exercise() catch { err => abort(err.to_string()) }
}
"""


def run(version):
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError("expected a numeric release version")
    dep = f"{PACKAGE}@{version}"
    with tempfile.TemporaryDirectory(prefix="steimpack-consumer-") as work:
        root = Path(work)
        (root / "moon.mod").write_text('name = "example/steimpack_consumer"\n', encoding="utf-8")
        subprocess.run(["moon", "add", dep], cwd=root, check=True)
        assert f'"{dep}"' in (root / "moon.mod").read_text(encoding="utf-8")
        (root / "moon.pkg").write_text(IMPORTS, encoding="utf-8")
        (root / "main.mbt").write_text(CONSUMER, encoding="utf-8")
        result = subprocess.run(["moon", "run", ".", "--target", "native", "--deny-warn"],
                                cwd=root, check=True, stdout=subprocess.PIPE, text=True)
        assert result.stdout.strip() == "verified public codec, UTC window and coverage", result.stdout
        print(result.stdout.strip(), dep)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version")
    run(parser.parse_args().version)
