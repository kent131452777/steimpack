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
  let tracker = @timeline.Tracker::new()
  guard tracker.step(record).is_empty() else { abort("unexpected timeline event") }
  match tracker.step(record) {
    [Overlap(_, ns)] if ns == -150000000N => println("verified public codec and timeline")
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
        assert result.stdout.strip() == "verified public codec and timeline", result.stdout
        print(result.stdout.strip(), dep)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version")
    run(parser.parse_args().version)
