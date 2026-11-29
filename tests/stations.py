"""Compare mixed-station selection and timeline events with EarthScope libmseed."""
import argparse
from dataclasses import dataclass
from hashlib import sha256
import json
from pathlib import Path

import numpy as np
from pymseed import MS3Record

from interop import ROOT, both_read, cli, lib_records, utc_ns
from reference_data import FILES


@dataclass
class Record:
    sid: str
    start: int
    payload: bytes
    pcm: bytes

    @property
    def samples(self):
        return len(self.pcm) // 4

    @property
    def stop(self):
        # Both physical instruments sampled at 20 Hz.
        return self.start + self.samples * 50_000_000


def station(name, *, as_v3=False):
    data = (ROOT / "tests/data" / name).read_bytes()
    assert sha256(data).hexdigest() == FILES[name][1]
    records = []
    for source in lib_records(data):
        assert source.samprate == 20
        pcm = np.asarray(source.datasamples, dtype="<i4").tobytes()
        if as_v3:
            output = MS3Record(reclen=4096, encoding=10)
            output.formatversion = 3
            output.sourceid, output.starttime, output.samprate = source.sourceid, source.starttime, 20
            wire, = output.generate(data_samples=source.datasamples, sample_type="i")
        else:
            wire = bytes(source.record)
        records.append(Record(source.sourceid, source.starttime, wire, pcm))
    return records


def wire_bytes(records):
    return b"".join(r.payload for r in records)


def ordered(records):
    return sorted(records, key=lambda r: (r.start, r.sid))


def with_offsets(records):
    offset = 0
    for r in records:
        yield offset, r
        offset += len(r.payload)


def check_selection(binary, archive, sid):
    data = wire_bytes(archive)
    selected = [(offset, r) for offset, r in with_offsets(archive) if r.sid == sid]
    rows = [json.loads(line) for line in cli(binary, "inspect", "--sid", sid, data=data).splitlines()]
    assert [(h["offset"], h["sourceId"], utc_ns(h["start"]), h["sampleCount"]) for h in rows] == [
        (offset, r.sid, r.start, r.samples) for offset, r in selected
    ]
    want = b"".join(r.pcm for _, r in selected)
    assert cli(binary, "decode", "--sid", sid, data=data) == want
    converted = cli(binary, "repack", "--sid", sid, "--encoding", "steim2", data=data)
    both_read(converted, np.frombuffer(want, dtype="<i4"))
    assert [(r.sourceid, r.starttime, r.samplecnt) for r in lib_records(converted)] == [
        (r.sid, r.start, r.samples) for _, r in selected
    ]
    return {"records": len(selected), "samples": len(want) // 4, "pcmSha256": sha256(want).hexdigest()}


def check_timeline(binary, records, tolerance, sid=None):
    args = ["timeline", "--tolerance-ns", str(tolerance)]
    if sid:
        args += ["--sid", sid]
    output = cli(binary, *args, data=wire_bytes(records))
    *events, summary = [json.loads(line) for line in output.splitlines()]
    expected = []
    end_by_source = {}
    selected = 0
    for offset, r in with_offsets(records):
        if sid and sid != r.sid:
            continue
        selected += 1
        if r.sid in end_by_source:
            delta = r.start - end_by_source[r.sid]
            if abs(delta) > tolerance:
                expected.append(("gap" if delta > 0 else "overlap", r.sid, offset, delta, r.start))
        end_by_source[r.sid] = max(end_by_source.get(r.sid, r.stop), r.stop)
    assert all(isinstance(e["deltaNs"], str) for e in events)
    actual = [(e["kind"], e["sourceId"], e["offset"], int(e["deltaNs"]), utc_ns(e["start"])) for e in events]
    assert actual == expected, (actual, expected)
    assert summary == {
        "kind": "summary", "records": selected, "gaps": sum(e[0] == "gap" for e in expected),
        "overlaps": sum(e[0] == "overlap" for e in expected), "rateChanges": 0, "unassessed": 0,
    }, summary
    return [e[3] for e in expected]


def run(binary):
    anmo = station("station.mseed")
    cola = station("cola.mseed", as_v3=True)
    clean = ordered(anmo + cola)
    assert (len(anmo), len(cola)) == (15, 16)
    selection = {sid: check_selection(binary, clean, sid) for sid in (anmo[0].sid, cola[0].sid)}
    strict = check_timeline(binary, clean, 0)
    assert strict == [1_000, -1_000, 1_000]
    assert check_timeline(binary, clean, 1_000) == []

    # Omit one ANMO record, repeat one COLA record, keep all other timestamps.
    changed = ordered(anmo[:5] + anmo[6:] + cola + [cola[5]])
    deltas = check_timeline(binary, changed, 1_000)
    assert sorted(deltas) == [-19_050_000_000, 21_400_000_000]
    assert check_timeline(binary, changed, 1_000, anmo[0].sid) == [21_400_000_000]
    assert check_timeline(binary, changed, 1_000, cola[0].sid) == [-19_050_000_000]
    return {
        "sourceVersions": {anmo[0].sid: 2, cola[0].sid: 3},
        "selection": selection, "originalDeltaNs": strict, "injectedDeltaNs": deltas,
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cli", type=Path, default=ROOT / "dist/steimpack.cjs")
    args = parser.parse_args()
    print(json.dumps(run(args.cli), indent=2))
