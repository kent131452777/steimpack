"""Acquire and verify the reference corpus used by the interoperability tests."""
from email.utils import parsedate_to_datetime
from hashlib import sha256
from pathlib import Path
from shutil import copyfile
from time import sleep, time
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

FDSN = "https://raw.githubusercontent.com/FDSN/miniSEED3/b306f6ccb6900afef195ba37c7263568f8531c24/reference-data/"
LIBMSEED = "https://raw.githubusercontent.com/EarthScope/libmseed/deb2146d3c0bffb5f86f070a24ccdf683fffffa6/test/data/"
STATION = "https://service.earthscope.org/fdsnws/dataselect/1/query?net=IU&sta=ANMO&loc=00&cha=BHZ&start=2010-02-27T06:30:00.000&end=2010-02-27T06:35:00.000"
FILES = {
    "s1.mseed3": (FDSN + "reference-sinusoid-steim1.mseed3", "539b4857e12043a3f0170bbd16aef2db3eafe1e7c476fd542594097533ead22d"),
    "s1.json": (FDSN + "reference-sinusoid-steim1.json", "4bb09e4020585be590b449075997614e1310506bfeaaf0fd79a9079f455bba8c"),
    "s2.mseed3": (FDSN + "reference-sinusoid-steim2.mseed3", "7ddcae1b95f18accb4641f596e9670ce50734c5b7a386fc4e3a4677f4ca21437"),
    "s2.json": (FDSN + "reference-sinusoid-steim2.json", "825555acf6a18bbd7d6e72a5ad42910defd2b2e3b9a0e9380b8780963ba660c3"),
    "station.mseed": (STATION, "c536794e4aaac4797971371eec79ab1b07b7ee17cf236109777c7ead72fe0a55"),
    "cola.mseed": (STATION.replace("sta=ANMO", "sta=COLA"), "5066e858a7bf932e9f2d2d58c6ddcbbea87be200c5fef47dad3b08aed3e9948f"),
}
for name, digest in {
    "reference-testdata-steim1.mseed2": "1b05cd8a196df414a726bf6ad692f2a4b9042e47905a64a78f9d346c624d4f0f",
    "reference-testdata-steim1-LE.mseed2": "71254ffb641ac267abee310688e7c83eabfe6fe649b0a83e9ea6fe2a8091c401",
    "reference-testdata-steim2.mseed2": "4ad1e5cb3ed9e5e398c8610dc26b52f202d895e8b2d14d7e8503ed026b0e2ed7",
    "reference-testdata-steim2-LE.mseed2": "87df5f5235338e8a82722441e94b899ce703737b3bb9a4b57b43d22793bb1b8f",
}.items():
    FILES[name] = (LIBMSEED + name, digest)


ARCHIVE_FILES = {
    name: (LIBMSEED + name, digest) for name, digest in {
        "testdata-detection.record.mseed2": "1a336bc0ea6118438ace4951cbf2d33c9568b2972c9d70705ed7eccda99a4b30",
        "reference-testdata-headeronly.mseed2": "3d3d8df17ae4bb51dc2328794080854fbccd8337719ba6aa045891c3851c6749",
        "testdata-oneseries-mixedlengths-mixedorder.mseed2": "a52370ebbbe9b9d8140ffa81df1389d18ce2db452db8932e5167cb3058bb3c0b",
        "testdata-oneseries-mixedlengths-mixedorder.mseed3": "12d6b9b3ec11a75c9f50e15c38fa1b5e6b41a8ad90bb1310338d53f42f75378c",
        "testdata-3channel-signal.mseed2": "1c462f3d7b39fb0d6c39a9fe96234bc2310c4d46a9539688d6ad1ac8e0bd3777",
        "testdata-3channel-signal.mseed3": "03e93a0d41308ae5d1ce11a67cb25f9dabffd523d7abe7745170e8c17ad62d4e",
        "reference-testdata-float32.mseed2": "2432c61296524df547b039b5cfc72d0a84cadddbe2d3c7c2174b453173484f9c",
        "reference-testdata-float64.mseed3": "0c06421edd842ffcf9a5b37f9176aeac15f53d8fda6c7a8d7550034c23d55c65",
        "reference-testdata-oddrate.mseed2": "d58eff202ba9c90b1d57701e0792d449ce16ce900ddf1daf0d82c21275e0e653",
        "reference-testdata-oddrate.mseed3": "d8f68ede6dab1dbf7adef2f430a6db62e1707587d831130ea27395d47a2f5dfd",
        "testdata-unapplied-timecorrection.mseed2": "f8d2b5b3919e385aaabb0ee17c7ca59c0985405ef39888fbcb9dc4e8c4d0f310",
    }.items()
}


OBSPY = "https://raw.githubusercontent.com/obspy/obspy/a629e8c021052904b6b8d62699d03f2a3721ae63/obspy/io/mseed/tests/data/"
NUMERIC_FILES = {
    "reference-testdata-float32.mseed2": ARCHIVE_FILES["reference-testdata-float32.mseed2"],
    "reference-testdata-float64.mseed3": ARCHIVE_FILES["reference-testdata-float64.mseed3"],
    **{name: (LIBMSEED + name, digest) for name, digest in {
        "reference-testdata-float32.mseed3": "477afb828c39b62a4d22a84c618c84fd506f92a2f344a9d34caca954ae4e93ea",
        "reference-testdata-float64.mseed2": "6f5910449d6f01252171617a660f1341420d980c2e6f0d67d80b8079abb4cdbd",
        "reference-testdata-int16.mseed2": "0366e5ee72198527dc0f0bd163336260d6d330f259192f64418f67a20e1ca1c9",
        "reference-testdata-int16.mseed3": "ba2b745c420cb4e649d170b5a1977a85729e3f8ef92bfbc01090e9de7efc764d",
        "reference-testdata-int32.mseed2": "eada809cfd5b6c367b2392d7d8416353e9afc9ddd6a18b1343af6c7ca00e66a6",
        "reference-testdata-int32.mseed3": "4ff46befee548d770e6fef4faab42633e26bc407735c7b86f0192558082a4960",
    }.items()},
    **{name: (OBSPY + name, digest) for name, digest in {
        "blockette300.mseed": "22370645fc0536a7a08169b0573409c5a2bf0d2e005b022ace6438c5a475af9f",
        "blockette310.mseed": "d27cf953c3588503f09885fe64a5f79274ce79c0315cd3ab32670cfa4accce08",
        "blockette320.mseed": "52f6a242a787b2dd4369b8866fba2e032b9bda981bbaedb9d0a953d92bd33881",
    }.items()},
    **{name: source for name, source in FILES.items()
       if name.endswith(".mseed2") or name in ("station.mseed", "cola.mseed")},
}


def retry_seconds(value, default):
    if not value:
        return default
    if value.isascii() and value.isdecimal():
        return int(value)
    try:
        return max(0, parsedate_to_datetime(value).timestamp() - time())
    except (OverflowError, TypeError, ValueError):
        return default


def fetch(url):
    request = Request(url, headers={"User-Agent": "SteimPack reference tests"})
    for attempt in range(4):
        try:
            with urlopen(request, timeout=30) as response:
                return response.read()
        except (TimeoutError, URLError) as error:
            delay = 5 * 2 ** attempt
            if isinstance(error, HTTPError):
                if error.code not in (408, 429, 500, 502, 503, 504):
                    raise RuntimeError(f"{url}: {error}") from error
                delay = retry_seconds(error.headers.get("Retry-After"), delay)
            if attempt == 3 or delay > 90:
                raise RuntimeError(f"{url}: {error}") from error
            sleep(delay)


def acquire(cache: Path, files=FILES) -> Path:
    cache.mkdir(parents=True, exist_ok=True)
    for name, (url, digest) in files.items():
        dest = cache / name
        if not dest.exists():
            station = Path(__file__).parent / "data" / name
            if station.is_file():
                copyfile(station, dest)
            else:
                data = fetch(url)
                if sha256(data).hexdigest() != digest:
                    raise ValueError(f"reference download changed: {name}")
                dest.write_bytes(data)
        if sha256(dest.read_bytes()).hexdigest() != digest:
            raise ValueError(f"unexpected reference SHA-256: {name}")
    return cache
