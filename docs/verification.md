# Build and verify

The library is written in MoonBit. Node.js is used for the optional CLI. Python and its reference packages are needed only for the external comparisons. CI runs on Windows and Linux with MoonBit `1.0.0-rc1+3c0520448`, Node.js 24 and Python 3.12.

```sh
moon version --all
moon fmt --check
moon check --target all --deny-warn
moon test --target js --deny-warn
moon test --target wasm-gc --deny-warn
moon run examples/records --target js
moon build bridge --target js --release --deny-warn
node tools/bundle-cli.cjs _build/js/release/build/bridge/bridge.js dist/steimpack.cjs
node --test tests/cli.test.cjs tests/cli.integration.test.cjs
```

## Independent comparisons

```sh
python -m pip install -r tests/requirements.txt
python tests/interop.py --report _build/interop.json
python tests/scale.py
```

The first run of `interop.py` fetches the official sinusoid examples and legacy reference records. It verifies each file's SHA-256 before decoding. The default cache is `_build/reference-data`. For offline use, point `--cache` at a directory containing the files named in `tests/reference_data.py`. The station segment is included in the repository.

| Input or experiment | Independent checks |
| --- | --- |
| FDSN Steim-1 and Steim-2 sinusoids | Compare all 500 and 499 samples with FDSN JSON. Their shared prefix is identical. Repacking the 500-point example as Steim-2 yields records of 499 and 1 because its final difference is 556,206,272. |
| Four miniSEED 2.4 fixtures from libmseed 3.6.0 | Both payload byte orders for both codecs. Compare all samples and each record's header, start and byte extent against libmseed. |
| IU.ANMO.00.BHZ, five minutes at 20 Hz | Compare all 6,000 samples across 15 source records. Convert v2 to v3 with each codec and decode with libmseed and SimpleMSeed. Check the identity, flags, original starts and translated extra headers. |
| Producer interoperability | libmseed and SimpleMSeed each generate v3 records in both codecs. SteimPack reads all four streams and compares every integer with the original. |
| Million-sample stream, 37 Hz | Encode and decode a 4,000,000-byte deterministic signal with each codec. Compare exact PCM bytes and every libmseed-decoded value. Check CRCs and each UTC start against an integer nanosecond oracle across leap-day midnight. |
| Corrupt or incomplete input | Tests cover mismatched CRC and Xn, reserved words, bad blockette offsets, impossible sample counts, incomplete records and partial int32 input. CLI tests also check that a failed file conversion preserves an existing destination. |

`tests/scale.py` prints machine-readable counts, encoded bytes, timings and input SHA-256. Timings depend on the machine. CI uploads the comparison results for each operating system.

The reference readers are `pymseed` (libmseed bindings) and the independent Python implementation SimpleMSeed. Short byte-order excerpts in codec tests come from EarthScope libmseed's Apache-2.0 test fixtures. The standalone CLI includes the MoonBit core license and notices. [pymseed](https://github.com/EarthScope/pymseed) · [SimpleMSeed](https://github.com/crotwell/simplemseed) · [libmseed license](https://github.com/EarthScope/libmseed/blob/v3.6.0/LICENSE) · [Station provenance and FDSN fixtures](../tests/data/README.md)
