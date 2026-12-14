#!/bin/bash
# Builds docs/flyer/RadarView-flyer.pdf from docs/flyer/flyer.html.
# Needs Google Chrome (used headless, with its own profile) and network access for the fonts.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/.build-manual/flyer"
OUT="$ROOT/docs/flyer/RadarView-flyer.pdf"
CHROME="${CHROME:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"
mkdir -p "$WORK"
"$CHROME" --headless --disable-gpu --user-data-dir="$WORK/chrome-profile" --virtual-time-budget=8000 \
  --no-pdf-header-footer --print-to-pdf="$OUT" "file://$ROOT/docs/flyer/flyer.html" 2>/dev/null
echo "$OUT"
