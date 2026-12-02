"""Compare encoding-preserving migration and tabular exports with independent readers."""
import argparse
import csv
from dataclasses import dataclass
from hashlib import sha256
from io import BytesIO, StringIO
import json
from pathlib import Path
import struct
import subprocess
from tempfile import TemporaryDirectory

from crc32c import crc32c
import numpy as np
from pymseed import MS3Record, sample_time, timestr2nstime
from simplemseed import readMSeed3Records

from archive_queries import check_reference_subset, iso
from interop import ROOT, cli
from native_check import mseed3
from reference_data import NUMERIC_FILES, acquire


@dataclass
class Record:
    sid: str
    start: int
    rate: float
    code: int
    flags: int
    samples: np.ndarray
    extra: dict


def read(data):
    # The ctypes reader reuses its storage on each step.
    return [Record(r.sourceid, r.starttime, r.samprate, r.encoding, r.flags,
                   np.asarray(r.datasamples).copy(), json.loads(r.extra) if r.extra else {})
            for r in MS3Record.from_buffer(data, unpack_data=True, validate_crc=True)]


def csv_values(output):
    table = csv.DictReader(StringIO(output.decode("utf-8"), newline=""))
    assert table.fieldnames == ["source_id", "time_utc", "value"]
    return [(row["source_id"], row["time_utc"], float(row["value"])) for row in table]


def check_file(binary, name, data):
    source = read(data)
    wire = cli(binary, "repack", "--encoding=preserve", data=data)
    restored = read(wire)
    independent = list(readMSeed3Records(BytesIO(wire), check_crc=True))
    assert len(restored) == len(independent) == len(source)
    if name.endswith(".mseed3"):
        assert wire == data
    for old, new, second in zip(source, restored, independent):
        assert (new.sid, new.start, new.rate, new.code, new.flags) == (old.sid, old.start, old.rate, old.code, old.flags)
        assert second.identifier == old.sid and second.header.encoding == old.code
        assert new.samples.dtype == old.samples.dtype and new.samples.tobytes() == old.samples.tobytes()
        np.testing.assert_array_equal(second.decompress(), old.samples)
        assert new.extra == second.eh
        check_reference_subset(new.extra, old.extra)
    expected = np.concatenate([r.samples for r in source]).astype("<f8").tobytes()
    assert cli(binary, "decode", "--format=f64le", data=data) == expected

    # Cut across a record boundary when possible. Compare every timestamp,
    # including the original clock corrections, with libmseed's sample clock.
    pivot = source[min(1, len(source) - 1)]
    left = pivot.start - 1_000_000_000
    right = pivot.start + 2_000_000_000
    options = ["--from", iso(left), "--until", iso(right), "--sid", pivot.sid]
    selected = []
    for rec in source:
        if rec.sid == pivot.sid:
            for i, value in enumerate(rec.samples):
                t = sample_time(rec.start, i, rec.rate)
                if left <= t < right:
                    selected.append((rec.sid, iso(t), float(value)))
    assert selected and csv_values(cli(binary, "decode", "--format=csv", *options, data=data)) == selected
    assert cli(binary, "decode", "--format=f64le", *options, data=wire) == np.asarray(
        [value for _, _, value in selected], dtype="<f8").tobytes()
    result = {"records": len(source), "samples": len(expected) // 8, "encoding": pivot.code,
              "windowSamples": len(selected), "f64leSha256": sha256(expected).hexdigest()}
    if name.startswith("blockette"):
        calibration, = restored[0].extra["FDSN"]["Calibration"]["Sequence"]
        result["sourceId"], result["calibration"] = pivot.sid, calibration
    return result


def legacy_ieee(words, width, header_order, data_order):
    rec = bytearray(512)
    rec[:20] = b"000001D TEST   BHZXX"
    struct.pack_into(header_order + "HH", rec, 20, 2024, 60)
    struct.pack_into(header_order + "Hhh", rec, 30, len(words), 4, 1)
    rec[39] = 1
    struct.pack_into(header_order + "HHHH", rec, 44, 64, 48, 1000, 0)
    rec[52:56] = bytes((4 if width == 4 else 5, int(data_order == ">"), 9, 0))
    lane = "I" if width == 4 else "Q"
    struct.pack_into(data_order + lane * len(words), rec, 64, *words)
    rec[64+width*len(words):] = b"\xa5" * (len(rec)-64-width*len(words))
    return rec


def ieee_edges(binary):
    patterns = {
        4: [0, 0x80000000, 1, 0x80000001, 0x7f800000, 0xff800000, 0x7f800001, 0xffc12345, 0x7f7fffff],
        8: [0, 0x8000000000000000, 1, 0x8000000000000001, 0x7ff0000000000000, 0xfff0000000000000,
            0x7ff0000000000001, 0xfff8123456789abc, 0x7fefffffffffffff],
    }
    checked = 0
    for width, words in patterns.items():
        little = struct.pack("<" + ("I" if width == 4 else "Q") * len(words), *words)
        for header_order in "<>":
            for data_order in "<>":
                source = legacy_ieee(words, width, header_order, data_order)
                result = cli(binary, "repack", "--encoding=preserve", data=source)
                record, = readMSeed3Records(BytesIO(result), check_crc=True)
                assert record.encodedDataBytes() == little and record.header.numSamples == len(words)
                if width == 8:
                    assert cli(binary, "decode", "--format=f64le", data=source) == little
                checked += 1
    return {"byteOrderCombinations": checked, "patternsPerWidth": 9}


def csv_stream(binary):
    rate, count = 37, 65_537
    start = timestr2nstime("2024-02-29T23:59:59.123456789Z")
    values = [((i % 2048) - 1024) / 8 for i in range(count)]
    wire = bytearray(mseed3(4, count, struct.pack(f"<{count}f", *values), rate))
    struct.pack_into("<I", wire, 4, 123_456_789)
    wire[12:15] = bytes((23, 59, 59))
    wire[28:32] = bytes(4)
    struct.pack_into("<I", wire, 28, crc32c(bytes(wire)))

    with TemporaryDirectory(prefix="steim-csv-") as tmp:
        src, dest = Path(tmp) / "input.mseed", Path(tmp) / "samples.csv"
        src.write_bytes(wire)
        subprocess.run(["node", str(binary.resolve()), "decode", src, "--format=csv", "-o", dest],
                       check=True, capture_output=True, timeout=60)
        with dest.open("r", encoding="utf-8", newline="") as file:
            rows = csv.reader(file)
            assert next(rows) == ["source_id", "time_utc", "value"]
            for i, (row, expected) in enumerate(zip(rows, values, strict=True)):
                timestamp = iso(start + (i * 1_000_000_000 + rate // 2) // rate)
                assert row[:2] == ["FDSN:XX_TEST__B_H_Z", timestamp] and float(row[2]) == expected, (i, row)
        digest = sha256(dest.read_bytes()).hexdigest()
    return {"rows": count, "rateHz": rate, "firstUTC": iso(start), "lastUTC": timestamp, "csvSha256": digest}


def run(binary, cache):
    results = {name: check_file(binary, name, (cache / name).read_bytes()) for name in NUMERIC_FILES}
    return {"referenceFiles": results, "ieeeEdges": ieee_edges(binary), "csvStream": csv_stream(binary),
            "recordsCompared": sum(r["records"] for r in results.values()),
            "samplesCompared": sum(r["samples"] for r in results.values())}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cli", type=Path, default=ROOT / "dist/steimpack.cjs")
    parser.add_argument("--cache", type=Path, default=ROOT / "_build/reference-data")
    args = parser.parse_args()
    print(json.dumps(run(args.cli, acquire(args.cache, NUMERIC_FILES)), indent=2))
