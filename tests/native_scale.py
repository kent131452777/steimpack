"""Check native archive throughput, 64-bit offsets and maximum-size Steim waveforms."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import platform
import re
import signal
import struct
import subprocess
import sys
import tempfile
from time import perf_counter


STATION = Path(__file__).with_name("data") / "station.mseed"
CASES = ("station_120_mib", "corrupt_after_4_gib", "steim2_max_samples")
TIMEOUT = 180
SAMPLE_COUNT = 1 << 24
# A decoded int32 array alone occupies 64 MiB. Allow ample room for the
# encoded record, the parser's payload copy and the native runtime.
STEIM_RSS_BUDGET_KIB = 56 * 1024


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


def crc32c(data):
    table = []
    for entry in range(256):
        for _ in range(8):
            entry = (entry >> 1) ^ (0x82f63b78 if entry & 1 else 0)
        table.append(entry)
    crc = 0xffffffff
    for byte in data:
        crc = table[(crc ^ byte) & 0xff] ^ (crc >> 8)
    return crc ^ 0xffffffff


def ramp_record():
    """miniSEED 3 / Steim-2, starting at zero with every integrated difference +1."""
    sid = b"FDSN:XX_RAMP__B_H_Z"
    seven_ones = 0x81111111  # Control 3, selector 2, seven signed four-bit lanes.
    first = struct.pack(">16I", 0x03ffffff, 0, SAMPLE_COUNT - 1, *[seven_ones] * 13)
    full = struct.pack(">16I", 0x3fffffff, *[seven_ones] * 15)
    full_frames, remaining = divmod(SAMPLE_COUNT - 13 * 7, 15 * 7)
    assert remaining == 15
    # The final frame has exactly 7 + 7 + 1 differences. All unused words are zero.
    last = struct.pack(">16I", 0x3e000000, seven_ones, seven_ones, 0x40000001, *[0] * 12)
    payload_size = 64 * (full_frames + 2)
    record = bytearray(struct.pack(
        "<2sBBIHHBBBBdIIBBHI", b"MS", 3, 0, 0, 2024, 60, 0, 0, 0, 11,
        20.0, SAMPLE_COUNT, 0, 1, len(sid), 0, payload_size,
    ) + sid + first)
    record.extend(full * full_frames)
    record.extend(last)
    struct.pack_into("<I", record, 28, crc32c(record))
    return record


def feed(write_fd, block, copies, trailer):
    with os.fdopen(write_fd, "wb") as stream:
        for _ in range(copies):
            stream.write(block)
        stream.write(trailer)


def timed_check(checker, source):
    linux = sys.platform.startswith("linux")
    with tempfile.TemporaryDirectory() as temp:
        rss_file = Path(temp) / "rss-kib"
        # GNU time launches the ELF from its own small address space, so
        # Python's fixture construction cannot inflate the checker's high-water mark.
        command = [checker]
        if linux:
            command = ["/usr/bin/time", "-q", "-f", "%M", "-o", rss_file, "--", checker]
        started = perf_counter()
        with subprocess.Popen(command, stdin=source, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, start_new_session=linux) as proc:
            try:
                out, err = proc.communicate(timeout=TIMEOUT)
            except subprocess.TimeoutExpired:
                if linux:
                    os.killpg(proc.pid, signal.SIGKILL)  # Stop both time and the checker.
                else:
                    proc.kill()
                proc.communicate()
                raise
            elapsed = perf_counter() - started
            result = subprocess.CompletedProcess(command, proc.returncode, out, err)
        peak_rss_kib = int(rss_file.read_text().strip()) if linux else None
        if linux and peak_rss_kib <= 0:
            raise ValueError("GNU time returned no peak RSS measurement")
    return result, elapsed, peak_rss_kib


def pipe_to_checker(checker, block, copies, trailer=b""):
    read_fd, write_fd = os.pipe()
    with ThreadPoolExecutor(max_workers=1) as feeder:
        with os.fdopen(read_fd, "rb") as source:
            done = feeder.submit(feed, write_fd, block, copies, trailer)
            result, elapsed, peak_rss_kib = timed_check(checker, source)
        # Closing our read end also wakes the producer if the checker failed early.
        try:
            done.result()
        except OSError as error:
            raise RuntimeError(f"input pipe closed early ({result.returncode}): {result.stderr!r}") from error
    return result, elapsed, peak_rss_kib


def check_summary(result, expected):
    if result.returncode != 0 or result.stderr:
        raise ValueError(f"checker failed ({result.returncode}): {result.stderr!r}")
    actual = json.loads(result.stdout)
    if actual != expected:
        raise ValueError(f"incorrect waveform summary: expected {expected!r}, got {actual!r}")
    return actual


def measure(checker, case):
    station = STATION.read_bytes()
    if case == "station_120_mib":
        result, elapsed, peak_rss_kib = pipe_to_checker(checker, station * 16, 1024)
        observation = check_summary(result, {
            "mode": "waveform", "records": 245760, "samples": 98304000, "bytes": 125829120,
        })
    elif case == "corrupt_after_4_gib":
        block = metadata_record(station)
        result, elapsed, peak_rss_kib = pipe_to_checker(checker, block, 256, b"MX")
        diagnostic = result.stderr.decode().strip()
        if (result.returncode != 1 or result.stdout or
                not re.search(r"\bbyte 4294967296:\s+invalid miniSEED 3 signature\b", diagnostic)):
            raise ValueError(f"unexpected 4 GiB result: {result.returncode}, {result.stdout!r}, {diagnostic!r}")
        observation = {
            "valid_records": 256, "corrupt_offset": 4294967296,
            "exit_code": result.returncode, "diagnostic": diagnostic,
        }
    else:
        block = ramp_record()
        result, elapsed, peak_rss_kib = pipe_to_checker(checker, block, 1)
        observation = check_summary(result, {
            "mode": "waveform", "records": 1, "samples": SAMPLE_COUNT, "bytes": len(block),
        })
        observation["decoded_int32_bytes"] = SAMPLE_COUNT * 4
        observation["peak_rss_budget_kib"] = STEIM_RSS_BUDGET_KIB
    return {**observation, "elapsed_seconds": round(elapsed, 3), "peak_rss_kib": peak_rss_kib}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("checker", type=Path)
    parser.add_argument("--case", choices=CASES, help=argparse.SUPPRESS)
    args = parser.parse_args()
    checker = args.checker.resolve(strict=True)
    cases = [args.case] if args.case else CASES
    runs = {case: measure(checker, case) for case in cases}
    report = runs[args.case] if args.case else {
        "platform": sys.platform, "machine": platform.machine(), "runs": runs,
    }
    print(json.dumps(report, indent=2), flush=True)
    # Keep the observed value in the JSON artifact even if the budget fails.
    observed = runs.get("steim2_max_samples", {}).get("peak_rss_kib")
    if observed is not None and observed > STEIM_RSS_BUDGET_KIB:
        sys.exit(f"Steim-2 peak RSS {observed} KiB exceeds the {STEIM_RSS_BUDGET_KIB} KiB budget")


if __name__ == "__main__":
    main()
