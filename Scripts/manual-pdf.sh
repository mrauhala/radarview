#!/bin/bash
# Builds build/RadarView-manual.pdf from docs/manual/*.md.
# Needs python3 and Google Chrome (used headless, with its own profile).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/.build-manual/pdf"
OUT="$ROOT/build/RadarView-manual.pdf"
CHROME="${CHROME:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"
mkdir -p "$WORK/img" "$ROOT/build"
if [ ! -x "$WORK/venv/bin/python" ]; then
  python3 -m venv "$WORK/venv"
  "$WORK/venv/bin/pip" -q install markdown
fi
# Smaller copies of the images keep the PDF a sensible size.
for f in "$ROOT"/docs/manual/img/*.png; do
  j="$WORK/img/$(basename "${f%.png}").jpg"
  if [ ! -f "$j" ] || [ "$f" -nt "$j" ]; then
    sips -s format jpeg -s formatOptions 78 -Z 1500 "$f" --out "$j" >/dev/null
  fi
done
"$WORK/venv/bin/python" "$ROOT/Scripts/manual-html.py" "$ROOT/docs/manual" "$WORK/manual.html"
"$CHROME" --headless --disable-gpu --user-data-dir="$WORK/chrome-profile" \
  --no-pdf-header-footer --print-to-pdf="$OUT" "file://$WORK/manual.html" 2>/dev/null
echo "$OUT"
