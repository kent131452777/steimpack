"""Stream the station and 4 GiB offset regressions through a native steimcheck."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import platform
import re
import struct
import subprocess
import sys
from time import perf_counter


STATION = Path(__file__).with_name("data") / "station.mseed"
CASES = ("station_120_mib", "corrupt_after_4_gib")
TIMEOUT = 180


def metadata_record(station):
    """A 16 MiB miniSEED 2 record with one blockette 1000 and no data section."""
    record = bytearray(1 << 24)
    record[:56] = station[:56]
    struct.pack_into(">H", record, 30, 0)  # Sample count.
    record[39] = 1                         # Blockette count.
    struct.pack_into(">H", record, 44, 0)  # Data offset.
    struct.pack_into(">H", record, 50, 0)  # Next blockette offset.
    record[54] = 24                        # Log2 of the record size.
    return record


def feed(write_fd, block, copies, trailer):
    with os.fdopen(write_fd, "wb") as stream:
        for _ in range(copies):
            stream.write(block)
        stream.write(trailer)


def pipe_to_checker(checker, block, copies, trailer=b""):
    read_fd, write_fd = os.pipe()
    with ThreadPoolExecutor(max_workers=1) as feeder:
        with os.fdopen(read_fd, "rb") as source:
            done = feeder.submit(feed, write_fd, block, copies, trailer)
            started = perf_counter()
            result = subprocess.run(
                [checker], stdin=source, capture_output=True, timeout=TIMEOUT,
            )
            elapsed = perf_counter() - started
        # Closing our read end also wakes the producer if the checker failed early.
        try:
            done.result()
        except OSError as error:
            raise RuntimeError(f"input pipe closed early ({result.returncode}): {result.stderr!r}") from error
    return result, elapsed


def measure(checker, case):
    station = STATION.read_bytes()
    if case == "station_120_mib":
        result, elapsed = pipe_to_checker(checker, station * 16, 1024)
        if result.returncode != 0 or result.stderr:
            raise ValueError(f"station check failed ({result.returncode}): {result.stderr!r}")
        observation = json.loads(result.stdout)
        expected = {"mode": "waveform", "records": 245760, "samples": 98304000, "bytes": 125829120}
        if observation != expected:
            raise ValueError(f"incorrect station summary: {observation!r}")
    else:
        block = metadata_record(station)
        result, elapsed = pipe_to_checker(checker, block, 256, b"MX")
        diagnostic = result.stderr.decode().strip()
        if (result.returncode != 1 or result.stdout or
                not re.search(r"\bbyte 4294967296:\s+invalid miniSEED 3 signature\b", diagnostic)):
            raise ValueError(f"unexpected 4 GiB result: {result.returncode}, {result.stdout!r}, {diagnostic!r}")
        observation = {
            "valid_records": 256, "corrupt_offset": 4294967296,
            "exit_code": result.returncode, "diagnostic": diagnostic,
        }
    peak_rss_kib = None
    if sys.platform.startswith("linux"):
        import resource
        # This worker's only child was the checker. Linux reports KiB.
        peak_rss_kib = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
        if peak_rss_kib <= 0:
            raise ValueError("the kernel returned no peak RSS measurement")
    return {**observation, "elapsed_seconds": round(elapsed, 3), "peak_rss_kib": peak_rss_kib}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("checker", type=Path)
    parser.add_argument("--case", choices=CASES, help=argparse.SUPPRESS)
    args = parser.parse_args()
    checker = args.checker.resolve(strict=True)
    if args.case:
        print(json.dumps(measure(checker, args.case)))
        return
    runs = {}
    for case in CASES:
        # A fresh worker isolates each checker's per-process peak RSS.
        worker = subprocess.run(
            [sys.executable, __file__, str(checker), "--case", case],
            stdout=subprocess.PIPE, check=True, timeout=TIMEOUT + 30,
        )
        runs[case] = json.loads(worker.stdout)
    print(json.dumps({"platform": sys.platform, "machine": platform.machine(), "runs": runs}, indent=2))


if __name__ == "__main__":
    main()
