"""Check the released CLI against FDSN vectors and two independent writers/readers."""
import argparse
from datetime import datetime, timezone
from io import BytesIO
import json
from pathlib import Path
import subprocess

import numpy as np
import crc32c
from pymseed import MS3Record
from pymseed.exceptions import MiniSEEDError
import simplemseed as sm
from simplemseed.mseed3 import Miniseed3Exception

from reference_data import FILES, acquire

ROOT = Path(__file__).resolve().parents[1]


def cli(binary, *args, data=b""):
    return subprocess.run(["node", binary, *args], input=data, capture_output=True, check=True).stdout


def pcm(data):
    return np.frombuffer(data, dtype="<i4")


def lib_records(data):
    return MS3Record.from_buffer(data, unpack_data=True, validate_crc=True)


def lib_samples(data):
    return np.concatenate([np.asarray(r.datasamples).copy() for r in lib_records(data)])


def simple_samples(data):
    return np.concatenate([r.decompress() for r in sm.readMSeed3Records(BytesIO(data), check_crc=True)])


def both_read(data, expected):
    np.testing.assert_array_equal(lib_samples(data), expected)
    np.testing.assert_array_equal(simple_samples(data), expected)


def check_corruption(binary, original):
    def rejected(command, wire, diagnostic):
        result = subprocess.run(["node", binary, command], input=wire, capture_output=True)
        assert result.returncode != 0 and not result.stdout, command
        assert diagnostic in result.stderr.decode().lower(), result.stderr

    damaged = bytearray(original)
    damaged[-1] ^= 1
    rejected("inspect", damaged, "crc")
    for reader, error in [(lib_samples, MiniSEEDError), (simple_samples, Miniseed3Exception)]:
        try:
            reader(damaged)
        except error as failure:
            assert "crc" in str(failure).lower()
        else:
            raise AssertionError("reference reader accepted a broken checksum")

    # A valid container CRC cannot detect a producer supplying the wrong Xn.
    valid_crc = bytearray(original)
    payload_at = 40 + valid_crc[33] + int.from_bytes(valid_crc[34:36], "little")
    valid_crc[payload_at + 11] ^= 1
    valid_crc[28:32] = bytes(4)
    valid_crc[28:32] = crc32c.crc32c(valid_crc).to_bytes(4, "little")
    assert len(inspect(binary, valid_crc)) == 1
    rejected("decode", valid_crc, "reverse integration constant")
    rejected("repack", valid_crc, "reverse integration constant")
    rejected("decode", original[:-1], "truncated")
    return ["CRC-32C", "Xn with recomputed CRC", "truncated record"]


def inspect(binary, data):
    return [json.loads(line) for line in cli(binary, "inspect", data=data).splitlines()]


def utc_ns(text):
    stamp, fraction = text.rstrip("Z").split(".")
    t = datetime.fromisoformat(stamp).replace(tzinfo=timezone.utc)
    delta = t - datetime(1970, 1, 1, tzinfo=timezone.utc)
    return (delta.days * 86400 + delta.seconds) * 1_000_000_000 + int(fraction.ljust(9, "0"))


def check_record_headers(binary, data):
    result = inspect(binary, data)
    reference = list((r.sourceid, r.starttime, r.samplecnt, r.samprate, r.encoding, r.reclen)
                     for r in lib_records(data))
    assert len(result) == len(reference)
    offset = 0
    for h, (sid, start, count, rate, encoding, length) in zip(result, reference):
        assert (h["sourceId"], utc_ns(h["start"]), h["sampleCount"], h["sampleRate"], h["encoding"],
                h["length"], h["offset"]) == (sid, start, count, rate, encoding, length, offset)
        offset += length
    assert offset == len(data)
    return result


def external_writers(binary, wave):
    results = {}
    for code, simple_encode in [(10, sm.encodeSteim1), (11, sm.encodeSteim2)]:
        msr = MS3Record(reclen=512, encoding=code)
        msr.formatversion = 3
        msr.sourceid = "FDSN:XX_TEST__L_H_Z"
        msr.set_starttime_str("2024-02-29T23:59:59.123456789Z")
        msr.samprate = 20
        lib_wire = b"".join(msr.generate(data_samples=wave, sample_type="i"))
        header = sm.MSeed3Header()
        header.encoding, header.numSamples = code, len(wave)
        header.year, header.dayOfYear, header.sampleRatePeriod = 2024, 60, 20
        simple_wire = sm.MSeed3Record(header, msr.sourceid, bytes(simple_encode(wave))).pack()
        for name, wire in [("libmseed", lib_wire), ("simplemseed", simple_wire)]:
            np.testing.assert_array_equal(pcm(cli(binary, "decode", data=wire)), wave)
            results[f"{name}-{code}"] = len(check_record_headers(binary, wire))
    return results


def run(binary, cache):
    results = {}
    official = []
    for index, count in [(1, 500), (2, 499)]:
        wire = (cache / f"s{index}.mseed3").read_bytes()
        source = json.loads((cache / f"s{index}.json").read_text())[0]
        want = np.asarray(source["Data"], dtype="<i4")
        header, = check_record_headers(binary, wire)
        assert (header["start"], header["sourceId"], header["sampleCount"]) == (source["StartTime"], source["SID"], count)
        np.testing.assert_array_equal(pcm(cli(binary, "decode", data=wire)), want)
        both_read(wire, want)
        official.append(want)
        results[f"fdsn-steim{index}"] = len(want)
    np.testing.assert_array_equal(official[0][:-1], official[1])
    assert int(official[0][-1]) - int(official[0][-2]) == 556206272
    split = cli(binary, "repack", "--encoding", "steim2", data=(cache / "s1.mseed3").read_bytes())
    split_headers = check_record_headers(binary, split)
    assert [h["sampleCount"] for h in split_headers] == [499, 1]
    both_read(split, official[0])
    results["fdsn-steim2-split"] = [499, 1]

    for name in sorted(FILES):
        if not name.endswith(".mseed2"):
            continue
        wire = (cache / name).read_bytes()
        want = lib_samples(wire)
        np.testing.assert_array_equal(pcm(cli(binary, "decode", data=wire)), want)
        headers = check_record_headers(binary, wire)
        results[name] = {"records": len(headers), "samples": len(want)}

    station = (cache / "station.mseed").read_bytes()
    wave = lib_samples(station)
    before = check_record_headers(binary, station)
    assert (len(before), len(wave)) == (15, 6000)
    np.testing.assert_array_equal(pcm(cli(binary, "decode", data=station)), wave)
    for encoding in ["steim1", "steim2"]:
        wire = cli(binary, "repack", "--encoding", encoding, data=station)
        after = check_record_headers(binary, wire)
        assert len(after) == len(before)
        for a, b in zip(before, after):
            assert all(a[k] == b[k] for k in ("sourceId", "start", "sampleCount", "sampleRate", "flags", "extraHeaders"))
        both_read(wire, wave)
        results[f"station-{encoding}"] = {"records": len(after), "samples": len(wave)}
    results["external-writers"] = external_writers(binary, wave)
    results["corruption"] = check_corruption(binary, (cache / "s2.mseed3").read_bytes())
    return results


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cli", type=Path, default=ROOT / "dist/steimpack.cjs")
    parser.add_argument("--cache", type=Path, default=ROOT / "_build/reference-data")
    parser.add_argument("--report", type=Path)
    args = parser.parse_args()
    report = json.dumps(run(args.cli, acquire(args.cache)), indent=2)
    print(report)
    if args.report:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(report + "\n", encoding="utf-8")
