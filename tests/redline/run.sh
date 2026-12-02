#!/bin/bash
# Save as Word on the review-printout fixtures, through the real app (headless self-test hook).
#   tests/redline/run.sh [path/to/Jack.app]     (default: build/Jack.app from ./build.sh)
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
APP="${1:-$DIR/../../build/Jack.app}"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
rc=0
run() {   # pdf mode
  local pdf="$DIR/$1" docx="$OUT/${1%.pdf}.docx"
  JACK_WORD_SELFTEST="$docx" JACK_WORD_SELFTEST_PDF="$pdf" "$APP/Contents/MacOS/Jack" > "$OUT/log.txt" 2>&1
  if [ ! -f "$docx" ]; then echo "FAIL $1: no document"; cat "$OUT/log.txt"; rc=1; return; fi
  python3 "$DIR/check_redline.py" "$2" "$docx" || rc=1
  if [ "$2" = markup ] && ! grep -q "Rebuilt from a Word review printout" "$OUT/log.txt"; then echo "FAIL $1: not rebuilt"; cat "$OUT/log.txt"; rc=1; fi
}
run word-markup-synthetic.pdf markup
run grey-sidebar-negative.pdf negative
exit $rc
