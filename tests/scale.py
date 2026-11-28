"""Verify a million-sample CLI round trip for each Steim encoding with libmseed."""

import argparse
import calendar
import hashlib
import json
import struct
import subprocess
import sys
import tempfile
from pathlib import Path
from time import perf_counter

import pymseed


SAMPLE_COUNT = 1_000_000
RATE = 37
FRAMES = 63
SID = "FDSN:XX_SCALE__B_H_Z"
START = "2024-02-29T23:45:00.123456789Z"
START_NS = calendar.timegm((2024, 2, 29, 23, 45, 0)) * 1_000_000_000 + 123_456_789


def make_signal() -> bytearray:
    """A triangular carrier with changing gain, fine jitter and abrupt baseline changes."""
    output = bytearray(SAMPLE_COUNT * 4)
    gains = (1, 8, 32, 128, 512, 2048, 32768)
    baselines = (0, 700_000_000, -700_000_000, 0)
    for i in range(SAMPLE_COUNT):
        triangle = 128 - abs(i % 512 - 256)
        gain = gains[(i // 8192) % len(gains)]
        baseline = baselines[(i // 47111) % len(baselines)]
        value = baseline + triangle * gain + (i * 11 % 15) - 7
        struct.pack_into("<i", output, i * 4, value)
    struct.pack_into("<ii", output, 391919 * 4, -2147483648, 2147483647)
    return output


def verify_records(path: Path, encoding: int, original: memoryview) -> dict:
    offset = record_bytes = records = frames = fractional_starts = 0
    minimum, maximum = SAMPLE_COUNT, 0
    with pymseed.MS3Record.from_file(path, unpack_data=True, validate_crc=True) as reader:
        for record in reader:
            count = record.samplecnt
            location = f"{path.name} record {records + 1} at sample {offset}"
            if record.formatversion != 3 or record.encoding != encoding:
                raise ValueError(f"{location} has the wrong miniSEED version or encoding")
            if record.sourceid != SID or record.samprate != RATE:
                raise ValueError(f"{location} has unexpected stream metadata")
            if count <= 0 or count != record.numsamples or offset + count > SAMPLE_COUNT:
                raise ValueError(f"{location} reports an invalid sample count of {count}")
            if not 0 < record.datalength <= FRAMES * 64 or record.datalength % 64:
                raise ValueError(f"{location} has an invalid frame payload length")
            # Absolute sample offsets avoid accumulating per-record rounding error.
            elapsed_ns, remainder = divmod(offset * 1_000_000_000, RATE)
            expected_start = START_NS + elapsed_ns + (2 * remainder >= RATE)
            if record.starttime != expected_start:
                raise ValueError(f"{location} starts {record.starttime - expected_start} ns off")
            fractional_starts += remainder != 0
            samples = record.datasamples
            actual = samples.tobytes() if sys.byteorder == "little" else struct.pack(f"<{count}i", *samples)
            if actual != original[offset * 4:(offset + count) * 4]:
                raise ValueError(f"{location} differs from the source when decoded by libmseed")
            # The reader reuses its backing record when advanced.
            del samples
            offset += count
            records += 1
            frames += record.datalength // 64
            minimum, maximum = min(minimum, count), max(maximum, count)
            record_bytes += record.reclen
    if offset != SAMPLE_COUNT or record_bytes != path.stat().st_size or not fractional_starts:
        raise ValueError(f"incomplete stream at {offset} samples and {record_bytes} bytes")
    return {
        "records": records,
        "frames": frames,
        "encoded_bytes": record_bytes,
        "samples_per_record": {"min": minimum, "max": maximum},
        "record_starts_rounded_to_nanoseconds": fractional_starts,
    }


def run(cli: Path, directory: Path, raw: Path, original: memoryview, name: str, code: int) -> dict:
    packed = directory / f"{name}.mseed"
    decoded = directory / f"{name}.i32"
    start = perf_counter()
    subprocess.run(
        ["node", cli, "encode", raw, packed, "--encoding", name, "--frames", str(FRAMES),
         "--sid", SID, "--start", START, "--rate", str(RATE)],
        check=True,
    )
    encoded_at = perf_counter()
    subprocess.run(["node", cli, "decode", packed, decoded], check=True)
    decoded_at = perf_counter()
    if decoded.read_bytes() != original:
        raise ValueError(f"{name} CLI round trip differs from the original little-endian int32 bytes")
    result = verify_records(packed, code, original)
    result["encode_seconds"] = round(encoded_at - start, 3)
    result["decode_seconds"] = round(decoded_at - encoded_at, 3)
    return result


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", nargs="?", type=Path, default=Path(__file__).resolve().parents[1] / "dist" / "steimpack.cjs")
    cli = parser.parse_args().cli.resolve(strict=True)
    original = memoryview(make_signal())
    report = {
        "samples": SAMPLE_COUNT,
        "raw_bytes": len(original),
        "sha256": hashlib.sha256(original).hexdigest(),
        "rate_hz": RATE,
        "start_utc": START,
        "first_to_last_sample_seconds": (SAMPLE_COUNT - 1) / RATE,
        "libmseed_version": pymseed.libmseed_version,
    }
    with tempfile.TemporaryDirectory(prefix="steimpack-scale-") as temp:
        directory = Path(temp)
        source = directory / "source.i32"
        source.write_bytes(original)
        for name, code in (("steim1", 10), ("steim2", 11)):
            report[name] = run(cli, directory, source, original, name, code)
    print(json.dumps(report, sort_keys=True))


if __name__ == "__main__":
    main()
