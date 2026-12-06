#!/usr/bin/env bash
# Execute the repository's locked Windows test environment in a disposable 64-bit Wine prefix.
set -euo pipefail
cd "$(dirname "$0")/../.."
scratch=$(mktemp -d)
export WINEPREFIX="$scratch/prefix" WINEARCH=win64 WINEDEBUG=-all
export WINEDLLOVERRIDES='winemenubuilder.exe=d;mscoree,mshtml='
unset DISPLAY WAYLAND_DISPLAY
cleanup() {
  wineserver -k 2>/dev/null || true
  rm -r -- "$scratch"
}
trap cleanup EXIT

archive="$scratch/python.zip"
curl --fail --silent --show-error --location \
  https://www.python.org/ftp/python/3.12.10/python-3.12.10-embed-amd64.zip -o "$archive"
echo "4acbed6dd1c744b0376e3b1cf57ce906f9dc9e95e68824584c8099a63025a3c3  $archive" | sha256sum --check
python3 -m zipfile -e "$archive" "$scratch/python"
uv export --project worker --locked --no-emit-project --output-file "$scratch/requirements.txt" >/dev/null
uv pip install --python-platform x86_64-pc-windows-msvc --python-version 3.12 --only-binary :all: \
  --require-hashes --no-deps --target "$scratch/python/packages" -r "$scratch/requirements.txt"
wineboot --init
printf '%s\n' python312.zip . packages "$(winepath -w "$PWD/worker")" 'import site' > "$scratch/python/python312._pth"
wine "$scratch/python/python.exe" -m pytest -q worker/tests
wine "$scratch/python/python.exe" tests/integration/windows-worker.py
