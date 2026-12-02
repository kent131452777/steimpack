"""Exercise shipped numeric waveform tools using only the Python standard library."""
import argparse
import csv
from io import StringIO
import json
import math
import os
from pathlib import Path
import struct
import subprocess
from tempfile import TemporaryDirectory

from native_check import mseed3


def floats():
    f32 = mseed3(4, 3, struct.pack("<3f", -1.25, -0.0, 2.5), 4.0)
    # Include a specific NaN payload and the smallest positive binary64 subnormal.
    f64 = mseed3(5, 2, struct.pack("<2Q", 0x7ff8000012345678, 1), 4.0)
    return f32 + f64


def check_native(exe):
    exe = Path(exe).resolve()
    wire = floats()
    with TemporaryDirectory(prefix="steim-install-") as tmp:
        directory = Path(tmp)
        sample = directory / "台站 float.mseed"
        sample.write_bytes(wire)
        env = None
        if os.name == "nt":
            # Only OS libraries on PATH, as on a workstation without a developer toolchain.
            system = Path(os.environ["SystemRoot"])
            env = {"SystemRoot": str(system), "PATH": os.pathsep.join(map(str, (system / "System32", system))),
                   "TEMP": tmp, "TMP": tmp}
        for args, data in (([sample], b""), (["-"], wire)):
            result = subprocess.run([exe, *args], input=data, capture_output=True, env=env, cwd=directory, timeout=20)
            assert result.returncode == 0 and not result.stderr, (result.returncode, result.stderr)
            assert json.loads(result.stdout) == {"records": 2, "samples": 5, "bytes": len(wire), "mode": "waveform"}
        bad = mseed3(5, 2, b"12345678", 4.0)
        failed = subprocess.run([exe], input=wire + bad, capture_output=True, env=env, cwd=directory, timeout=20)
        assert failed.returncode and not failed.stdout and f"byte {len(wire)}".encode() in failed.stderr


def check_cli(cli_path):
    def run(*args):
        return subprocess.run(["node", cli_path, *args], input=floats(), capture_output=True, check=True, timeout=20).stdout
    values = run("decode", "--format=f64le")
    assert values == struct.pack("<3d2Q", -1.25, -0.0, 2.5, 0x7ff8000012345678, 1)
    assert run("repack", "--encoding=preserve") == floats()
    text = run("decode", "--format=csv", "--from", "2024-02-29T00:00:00.25Z",
               "--until", "2024-02-29T00:00:00.5Z").decode("utf-8")
    rows = list(csv.DictReader(StringIO(text)))
    assert len(rows) == 2 and rows[0]["value"] == "-0" and float(rows[1]["value"]) == math.ulp(0.0)
    assert [(r["source_id"], r["time_utc"]) for r in rows] == [
        ("FDSN:XX_TEST__B_H_Z", "2024-02-29T00:00:00.250000000Z")] * 2


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--native", type=Path)
    parser.add_argument("--cli", type=Path)
    args = parser.parse_args()
    if not (args.native or args.cli):
        parser.error("supply --native or --cli")
    if args.native:
        check_native(args.native)
    if args.cli:
        check_cli(args.cli)
    print("Released numeric waveform checks passed.")
