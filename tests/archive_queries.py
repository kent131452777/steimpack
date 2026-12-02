"""Compare archive windows, final coverage and SEED annotations with EarthScope libmseed."""
import argparse
from collections import namedtuple
from datetime import datetime, timezone
from hashlib import sha256
from io import BytesIO
import json
from math import isclose
from pathlib import Path
from random import Random
import struct
import subprocess

import numpy as np
from pymseed import MS3Record, sample_time, timestr2nstime
from simplemseed import readMSeed3Records

from interop import ROOT, cli, utc_ns
from native_scale import SAMPLE_COUNT, ramp_record
from reference_data import ARCHIVE_FILES, acquire
from stations import station, wire_bytes


RecordHeader = namedtuple("RecordHeader", "sourceid starttime samprate samplecnt encoding reclen")


def iso(ns):
    seconds, nanos = divmod(ns, 1_000_000_000)
    stamp = datetime.fromtimestamp(seconds, timezone.utc).strftime("%Y-%m-%dT%H:%M:%S")
    return f"{stamp}.{nanos:09d}Z"


def rows(data):
    return [json.loads(line) for line in data.splitlines()]


def read_archive(data):
    return MS3Record.from_buffer(data, unpack_data=True, validate_crc=True)


def window(binary, data, lo, hi, sid=None, *, integer=True):
    # Derive every sample timestamp from the external reader. Its rounding is
    # particularly visible when a boundary cuts between 1080 Hz samples.
    raw = bytearray()
    pcm = bytearray()
    count = 0
    for r in read_archive(data):
        if sid is not None and r.sourceid != sid:
            continue
        indices = [i for i in range(r.samplecnt) if lo <= sample_time(r.starttime, i, r.samprate) < hi]
        if not indices and not (r.samplecnt == 0 and lo <= r.starttime < hi):
            continue
        raw.extend(r.record)
        count += len(indices)
        if integer and indices:
            pcm.extend(np.asarray(r.datasamples, dtype="<i4")[indices].tobytes())
    args = ["--from", iso(lo), "--until", iso(hi)]
    if sid is not None:
        args += ["--sid", sid]
    assert cli(binary, "select", *args, data=data) == raw, (args, len(raw))
    if integer:
        assert cli(binary, "decode", *args, data=data) == pcm, (args, count)
    return {"samples": count, "recordBytes": len(raw), "rawSha256": sha256(raw).hexdigest(),
            **({"pcmSha256": sha256(pcm).hexdigest()} if integer else {})}


def union(records, tolerance):
    intervals = sorted((r.sid, r.start, r.stop) for r in records)
    spans = []
    for sid, start, stop in intervals:
        if not spans or sid != spans[-1][0] or start - spans[-1][2] > tolerance:
            spans.append([sid, start, stop, stop - start, 0])
            continue
        prev = spans[-1]
        prev[3] += max(0, stop - max(start, prev[2]))
        prev[4] += max(0, start - prev[2])
        prev[2] = max(stop, prev[2])
    return spans


def coverage(binary, records, tolerance):
    spans = union(records, tolerance)
    *seen, summary = rows(cli(binary, "availability", "--tolerance-ns", str(tolerance), data=wire_bytes(records)))
    assert summary == {"kind": "summary", "records": len(records), "coveredSources": len({r.sid for r in records}),
                       "spans": len(spans), "unassessed": 0}, summary
    assert [[r["sourceId"], utc_ns(r["start"]), utc_ns(r["endExclusive"]), int(r["coveredNs"]), int(r["bridgedNs"])]
            for r in seen if r["kind"] == "span"] == spans
    assert len(seen) == len(spans)
    return [{"sid": s, "start": iso(a), "endExclusive": iso(b), "coveredNs": str(c), "bridgedNs": str(d)}
            for s, a, b, c, d in spans]


def check_stations(binary):
    anmo = station("station.mseed")
    cola = station("cola.mseed", as_v3=True)
    lo = timestr2nstime("2010-02-27T06:32:00Z")
    original = anmo + cola
    cut = window(binary, wire_bytes(original), lo, lo + 10_000_000_000, anmo[0].sid)
    assert (cut["samples"], cut["pcmSha256"]) == (200, "ad3bc6c57e66336132b2e8e056e2b1178e13cbb5723ef7ecb45dd1ed8e930489")
    omitted = anmo[:5] + anmo[6:] + cola + [cola[5]]
    Random(20240229).shuffle(omitted)
    missing = coverage(binary, omitted, 1000)
    assert len(missing) == 3
    backfilled = omitted + [anmo[5]]
    spans = coverage(binary, backfilled, 1000)
    assert spans == coverage(binary, list(reversed(original)), 1000) and len(spans) == 2
    strict = coverage(binary, backfilled, 0)
    retransmitted = omitted * 1024 + [anmo[5]]
    assert coverage(binary, retransmitted, 1000) == spans
    return {"window10s": cut, "missingRecordSpans": missing, "afterBackfill": spans, "zeroTolerance": strict,
            "retransmittedRecordsWithLateBackfill": len(retransmitted)}


def check_reference_subset(actual, expected):
    if isinstance(expected, dict):
        for key, value in expected.items():
            check_reference_subset(actual[key], value)
    elif isinstance(expected, list):
        assert len(actual) == len(expected)
        for a, b in zip(actual, expected):
            check_reference_subset(a, b)
    elif isinstance(expected, float):
        # libmseed serializes float32 fields to a short decimal.
        assert isclose(actual, expected, rel_tol=1e-6, abs_tol=1e-9), (actual, expected)
    elif isinstance(expected, str) and expected.endswith("Z") and "T" in expected and expected[:4].isdigit():
        assert timestr2nstime(actual) == timestr2nstime(expected), (actual, expected)
    else:
        assert actual == expected, (actual, expected)


def check_annotations(binary, original):
    old, = read_archive(original)
    assert cli(binary, "select", data=original) == original
    assert window(binary, original, old.starttime, old.starttime + 1)["recordBytes"] == len(original)
    migrated = cli(binary, "repack", data=original)
    result, = read_archive(migrated)
    assert (result.formatversion, result.sourceid, result.starttime, result.samplecnt) == (3, old.sourceid, old.starttime, 0)
    extra = json.loads(result.extra)["FDSN"]
    independent, = readMSeed3Records(BytesIO(migrated), check_crc=True)
    assert (independent.identifier, independent.header.numSamples, independent.eh["FDSN"]) == (old.sourceid, 0, extra)
    check_reference_subset(extra, json.loads(old.extra)["FDSN"])
    return {k: extra[k] for k in ("Event", "Time", "Clock") if k in extra}


def check_corpus(binary, cache):
    report = {}
    for name in ARCHIVE_FILES:
        data = (cache / name).read_bytes()
        # The binding reuses the underlying C record as the iterator advances.
        records = [RecordHeader(r.sourceid, r.starttime, r.samprate, r.samplecnt, r.encoding, r.reclen)
                   for r in read_archive(data)]
        if "headeronly" in name or "detection" in name:
            report[name] = check_annotations(binary, data)
            continue
        assert cli(binary, "select", data=data) == data, name
        start = min(r.starttime for r in records)
        rate = records[0].samprate
        end = max(sample_time(r.starttime, r.samplecnt, r.samprate) for r in records)
        sid = records[0].sourceid
        # Choose an exact sample on the left and one nanosecond past another
        # on the right. Cross record boundaries on the three-channel files.
        left = sample_time(start, 3, rate)
        right = min(end, sample_time(start, 170, rate) + 1)
        integer = records[0].encoding not in (4, 5)
        cut = window(binary, data, left, right, sid, integer=integer)
        assert cut["samples"] > 0
        report[name] = {"records": len(records), "samples": sum(r.samplecnt for r in records),
                        "sources": sorted({r.sourceid for r in records}), "window": cut}
        if "mixedlengths" in name and name.endswith("mseed2"):
            lengths = [r.reclen for r in records]
            assert lengths == [128, 1024, 8192, 512, 4096, 256, 2048]
            report[name]["recordSizes"] = lengths
        if "3channel" in name:
            assert len(records) == 107 and report[name]["samples"] == 12600
            channels = {sid: cut}
            for channel in report[name]["sources"]:
                if channel != sid:
                    channels[channel] = window(binary, data, left, right, channel)
            assert len(channels) == 3 and all(result["samples"] > 0 for result in channels.values())
            report[name]["channelWindows"] = channels
    return report


def check_large_window(binary):
    record = ramp_record()
    start = timestr2nstime("2024-02-29T00:00:00Z")
    point = SAMPLE_COUNT - 4
    args = ["--from", iso(start + point * 50_000_000), "--until", iso(start + (point + 3) * 50_000_000)]
    result = cli(binary, "decode", *args, data=record)
    assert result == struct.pack("<3i", point, point + 1, point + 2)
    cut = struct.pack("<3d", point, point + 1, point + 2)
    csv = "source_id,time_utc,value\r\n" + "".join(
        f"FDSN:XX_RAMP__B_H_Z,{iso(start + i * 50_000_000)},{i}\r\n" for i in range(point, point + 3))
    for fmt, expected in (("f64le", cut), ("csv", csv.encode("ascii"))):
        child = subprocess.run(["node", "--max-old-space-size=32", binary, "decode", f"--format={fmt}", *args],
                               input=record, capture_output=True, check=True, timeout=60)
        assert child.stdout == expected, fmt
    return {"inputSamples": SAMPLE_COUNT, "inputBytes": len(record), "selectedSamples": 3,
            "pcmSha256": sha256(result).hexdigest(), "f64leSha256": sha256(cut).hexdigest(),
            "csvSha256": sha256(csv.encode("ascii")).hexdigest()}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cli", type=Path, default=ROOT / "dist/steimpack.cjs")
    parser.add_argument("--cache", type=Path, default=ROOT / "_build/reference-data")
    args = parser.parse_args()
    cache = acquire(args.cache, ARCHIVE_FILES)
    print(json.dumps({"stations": check_stations(args.cli), "earthscope": check_corpus(args.cli, cache),
                      "largeWindow": check_large_window(args.cli)}, indent=2))
