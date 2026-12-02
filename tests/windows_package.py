"""Package and test the x86-64 Windows validator with its redistribution notices."""
import argparse
from pathlib import Path
import struct
from tempfile import TemporaryDirectory
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

from released_numeric import check_native


ROOT = Path(__file__).resolve().parents[1]
NOTICES = ["LICENSE", "third_party/moonbit-core/LICENSE", "third_party/moonbit-core/NOTICE",
           "third_party/moonbit-runtime/CREDITS.md"]


def verify(archive):
    with ZipFile(archive) as packed, TemporaryDirectory(prefix="steim-extracted-") as tmp:
        assert sorted(packed.namelist()) == sorted(["steimcheck.exe", *NOTICES]), packed.namelist()
        for name in NOTICES:
            assert packed.read(name) == (ROOT / name).read_bytes()
        exe = packed.read("steimcheck.exe")
        assert exe[:2] == b"MZ"
        pe, = struct.unpack_from("<I", exe, 0x3c)
        assert exe[pe:pe+4] == b"PE\0\0" and struct.unpack_from("<H", exe, pe+4)[0] == 0x8664
        extracted = Path(tmp) / "steimcheck.exe"
        extracted.write_bytes(exe)
        check_native(extracted)


def build(exe, archive):
    archive.parent.mkdir(parents=True, exist_ok=True)
    with ZipFile(archive, "w") as packed:
        for name, path in [("steimcheck.exe", exe), *((n, ROOT / n) for n in NOTICES)]:
            # ZipInfo defaults to the ZIP epoch; one binary produces a deterministic archive.
            info = ZipInfo(name)
            info.compress_type = ZIP_DEFLATED
            packed.writestr(info, path.read_bytes())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--build-from", type=Path, metavar="EXE")
    args = parser.parse_args()
    if args.build_from:
        build(args.build_from, args.archive)
    verify(args.archive)
    print("Verified extracted Windows x86-64 executable, file/pipe I/O and redistribution notices.")
