#!/usr/bin/env bash
# Exercise an extracted Linux binary as an ordinary user on Debian.
set -euo pipefail

checker=$(realpath "${1:?expected the path to the extracted steimcheck}")
samples=$(cd "$(dirname "$0")/data" && pwd)
docker run --rm --network none --read-only --user 65534:65534 --cap-drop=ALL \
  --mount "type=bind,source=$checker,target=/steimcheck,readonly" \
  --mount "type=bind,source=$samples,target=/samples,readonly" \
  debian:bookworm-slim sh -ec '
    if command -v node || command -v python3 || command -v moon; then exit 1; fi
    /steimcheck /samples/station.mseed
    /steimcheck < /samples/cola.mseed
  ' | jq -se '
    length == 2 and
    .[0] == {"records":15,"samples":6000,"bytes":7680,"mode":"waveform"} and
    .[1] == {"records":16,"samples":6000,"bytes":8192,"mode":"waveform"}
  '
