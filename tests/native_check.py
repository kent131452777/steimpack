"""Run the standalone steimcheck executable against miniSEED files and pipes."""

import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import time
import unittest


STATION = Path(__file__).with_name("data") / "station.mseed"
PROGRAM = None


def mseed3(encoding=0, count=0, payload=b"", rate=0.0):
    """Build a v3 record with an independent bitwise CRC-32C."""
    sid = b"FDSN:XX_TEST__B_H_Z"
    record = bytearray(struct.pack(
        "<2sBBIHHBBBBdIIBBHI", b"MS", 3, 0, 0, 2024, 60,
        0, 0, 0, encoding, rate, count, 0, 1, len(sid), 0, len(payload),
    ) + sid + payload)
    crc = 0xffffffff
    for byte in record:
        crc ^= byte
        for _ in range(8):
            crc = (crc >> 1) ^ (0x82f63b78 if crc & 1 else 0)
    struct.pack_into("<I", record, 28, crc ^ 0xffffffff)
    return bytes(record)


def invoke(*args, data=b""):
    return subprocess.run([PROGRAM, *args], input=data, capture_output=True, timeout=15)


def fragmented(chunks):
    with subprocess.Popen([PROGRAM, "-"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE) as proc:
        for chunk in chunks:
            proc.stdin.write(chunk)
            proc.stdin.flush()
            time.sleep(0.02)
        stdout, stderr = proc.communicate(timeout=15)
        return subprocess.CompletedProcess(proc.args, proc.returncode, stdout, stderr)


def without_eof(*chunks):
    with subprocess.Popen([PROGRAM], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE) as proc:
        try:
            for index, chunk in enumerate(chunks):
                if index:
                    time.sleep(0.12)
                proc.stdin.write(chunk)
                proc.stdin.flush()
            # A reader waiting for more bytes or for archive EOF hangs.
            code = proc.wait(timeout=10)
            return subprocess.CompletedProcess(proc.args, code, proc.stdout.read(), proc.stderr.read())
        finally:
            if proc.poll() is None:
                proc.kill()


class NativeCheck(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if PROGRAM is None or not PROGRAM.is_file():
            raise AssertionError(f"build steimcheck and pass its executable path: {PROGRAM}")

    def summary(self, result, records, samples, size, mode="waveform"):
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, b"")
        self.assertTrue(result.stdout.strip(), "expected a JSON summary")
        self.assertEqual(json.loads(result.stdout), {
            "records": records, "samples": samples, "bytes": size, "mode": mode,
        })

    def failure(self, result, offset, reason):
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, b"")
        message = result.stderr.decode("utf-8")
        self.assertRegex(message, rf"\bbyte {offset}\b")
        self.assertRegex(message, reason)

    def test_station_file_and_pipe(self):
        station = STATION.read_bytes()
        self.summary(invoke(data=station), 15, 6000, 7680)
        with STATION.open("rb") as source:
            result = subprocess.run([PROGRAM], stdin=source, capture_output=True, timeout=15)
        self.summary(result, 15, 6000, 7680)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "地震 archive.ms"
            path.write_bytes(station)
            self.summary(invoke(path), 15, 6000, 7680)

    def test_fragmented_mixed_stream(self):
        metadata = mseed3()
        archive = metadata + STATION.read_bytes()[:512] + metadata
        splits = (0, 2, 37, len(metadata) + 4, len(metadata) + 53, len(archive))
        result = fragmented(archive[lo:hi] for lo, hi in zip(splits, splits[1:]))
        self.summary(result, 3, 419, len(archive))

    def test_incomplete_header_retains_known_format_error(self):
        result = fragmented([STATION.read_bytes() + b"M", b"S\x04"])
        self.failure(result, 7680, r"(?i)unsupported.*version")

    def test_split_signatures_fail_while_writer_is_open(self):
        station = STATION.read_bytes()
        for fragments, reason in [
            ([b"M", b"X"], "signature"),
            ([b"M", b"S", b"\x04"], "version"),
            ([b"00000", b"!"], "sequence"),
        ]:
            with self.subTest(reason=reason):
                result = without_eof(station + fragments[0], *fragments[1:])
                self.failure(result, len(station), reason)

    def test_truncated_header_and_payload_offsets(self):
        station = STATION.read_bytes()
        self.failure(invoke(data=station[:-1]), 7168, r"(?i)truncated|incomplete")
        self.failure(invoke(data=station + b"MS\x03"), 7680, r"(?i)truncated|incomplete")

    def test_headers_only_skips_waveforms_but_checks_crc(self):
        payload = bytearray(STATION.read_bytes()[64:512])
        good = mseed3(11, 419, payload, 20.0)
        self.summary(invoke(data=good), 1, 419, len(good))
        payload[11] ^= 1  # Reverse integration constant Xn.
        wrong_xn = mseed3(11, 419, payload, 20.0)
        self.failure(invoke(data=good + wrong_xn), len(good), r"Xn")
        self.summary(invoke("--headers-only", data=wrong_xn), 1, 419, len(good), "headers")
        bad_crc = bytearray(good)
        bad_crc[-1] ^= 1
        for args in ([], ["--headers-only"]):
            self.failure(invoke(*args, data=good + bad_crc), len(good), r"CRC")

    def test_float_waveforms_check_declared_extents(self):
        single = mseed3(4, 2, struct.pack("<II", 0x80000000, 0x7fc01234), 20.0)
        double = mseed3(5, 2, struct.pack("<dd", -3.25, float("inf")), 1.0)
        archive = single + double
        self.summary(invoke(data=archive), 2, 4, len(archive))
        for encoding, width in [(4, 4), (5, 8)]:
            for length in [2 * width - 1, 2 * width + 1]:
                with self.subTest(encoding=encoding, length=length):
                    bad = mseed3(encoding, 2, bytes(length), 1.0)
                    self.failure(invoke(data=archive + bad), len(archive), r"payload|sample count")
                    self.summary(invoke("--headers-only", data=bad), 1, 2, len(bad), "headers")

    def test_opaque_payloads_and_64_bit_totals(self):
        opaque = mseed3(200, 0x7fffffff, b"opaque", 1.0)
        unknown_count = mseed3(0, 0, b"annotation")
        self.failure(invoke(data=opaque), 0, r"(?i)encoding")
        self.failure(invoke(data=unknown_count), 0, r"(?i)sample count")
        data = opaque + opaque + unknown_count
        self.summary(invoke("--headers-only", "-", data=data), 3, 4294967294,
                     len(data), "headers")

    def test_empty_stream(self):
        self.summary(invoke(), 0, 0, 0)
        self.summary(invoke("--headers-only"), 0, 0, 0, "headers")

    def test_oversized_header_fails_while_writer_is_open(self):
        prefix = bytearray(mseed3()[:40])
        struct.pack_into("<I", prefix, 36, 16 * 1024 * 1024)
        self.failure(without_eof(prefix), 0, r"16 MiB")

    def test_minimum_legacy_record_before_a_larger_record(self):
        station = STATION.read_bytes()
        small = bytearray(station[:128])
        struct.pack_into(">H", small, 30, 16)
        small[52] = 3  # 16 big-endian int32 samples fill the 64-byte data section.
        small[54] = 7  # 128-byte physical record.
        struct.pack_into(">16i", small, 64, *range(-8, 8))
        self.summary(fragmented([small[:54], small[54:64], small[64:] + station]), 16, 6016, len(small) + len(station))
        self.failure(invoke(data=small + b"MS!"), len(small), r"(?i)format version")

    def test_late_legacy_length_and_maximum_size(self):
        station = STATION.read_bytes()
        late = bytearray(512)
        late[:48] = station[:48]
        late[39] = 1
        struct.pack_into(">HH", late, 44, 0, 504)  # Last eight bytes are blockette 1000.
        late[504:512] = station[48:56]
        struct.pack_into(">H", late, 506, 0)
        self.failure(without_eof(late), 0, r"(?i)nonzero sample count")
        struct.pack_into(">H", late, 30, 0)
        late[510] = 24
        large = late.ljust(16 * 1024 * 1024, b"\0")
        self.summary(invoke(data=large), 1, 0, len(large))

    @unittest.skipUnless(hasattr(os, "mkfifo"), "requires a POSIX FIFO")
    def test_named_fifo(self):
        with tempfile.TemporaryDirectory() as tmp:
            fifo = Path(tmp) / "station.fifo"
            os.mkfifo(fifo)
            copy = (
                "from pathlib import Path\n"
                "import sys\n"
                "Path(sys.argv[2]).write_bytes(Path(sys.argv[1]).read_bytes())"
            )
            with subprocess.Popen([sys.executable, "-c", copy, STATION, fifo]) as writer:
                try:
                    self.summary(invoke(fifo), 15, 6000, 7680)
                    self.assertEqual(writer.wait(timeout=10), 0)
                finally:
                    writer.kill()

    def test_help_usage_and_file_errors(self):
        help_text = invoke("--help")
        self.assertEqual(help_text.returncode, 0, help_text.stderr)
        self.assertIn(b"--headers-only", help_text.stdout)
        for args in (["--unknown"], ["-", "-"]):
            result = invoke(*args)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stdout, b"")
            self.assertIn(b"steimcheck", result.stderr)
        with tempfile.TemporaryDirectory() as tmp:
            self.failure(invoke(Path(tmp) / "missing"), 0, r"(?i)open|file")


if __name__ == "__main__":
    PROGRAM = Path(sys.argv.pop(1)).resolve() if len(sys.argv) > 1 else None
    unittest.main()
