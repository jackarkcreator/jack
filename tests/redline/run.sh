#!/bin/bash
# Save as Word on the review-printout fixtures, through the real app (headless self-test hook),
# plus the hostile-PDF regressions through a harness built from the redline sources.
#   tests/redline/run.sh [path/to/Jack.app]     (default: build/Jack.app from ./build.sh)
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$DIR/../../Sources"
APP="${1:-$DIR/../../build/Jack.app}"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
rc=0
LIMIT=30          # seconds: a hang is a failure (the detector's own budget is 3 s)
limit() { perl -e 'alarm shift; exec @ARGV' "$LIMIT" "$@"; }   # exit 142 on timeout

run() {   # pdf mode
  local pdf="$DIR/$1" docx="$OUT/${1%.pdf}.docx"
  JACK_WORD_SELFTEST="$docx" JACK_WORD_SELFTEST_PDF="$pdf" "$APP/Contents/MacOS/Jack" > "$OUT/log.txt" 2>&1
  if [ ! -f "$docx" ]; then echo "FAIL $1: no document"; cat "$OUT/log.txt"; rc=1; return; fi
  python3 "$DIR/check_redline.py" "$2" "$docx" || rc=1
  if [ "$2" != negative ] && ! grep -q "Rebuilt from a Word review printout" "$OUT/log.txt"; then echo "FAIL $1: not rebuilt"; cat "$OUT/log.txt"; rc=1; fi
}
run word-markup-synthetic.pdf markup
# One reviewer who only inserts (underlined, nothing struck) plus comments: the comment labels
# prove the printout, so the underlined colour is a reviewer and its text comes out as w:ins.
run word-markup-insert-only.pdf insert-only
run grey-sidebar-negative.pdf negative
# A grey sidebar, a border line left of the text and an underlined coloured link: not a review
# printout (it once came out as a fake tracked change and a "Markup" comment).
run invoice-sidebar-link-negative.pdf negative

# Hostile PDFs (code review findings 1 to 3) and two positive controls, made up on the fly.
H="$OUT/hostile"
python3 "$DIR/make_hostile.py" "$H" || { echo "FAIL make_hostile.py"; exit 1; }
cp "$DIR/robust.swift" "$OUT/main.swift"     # top-level code must live in main.swift
if ! swiftc -O "$SRC/RedlineScanner.swift" "$SRC/RedlineRebuildEngine.swift" "$SRC/DocxWriter.swift" "$OUT/main.swift" \
     -o "$OUT/robust" > "$OUT/swiftc.txt" 2>&1; then
  echo "FAIL robust harness does not build"; cat "$OUT/swiftc.txt"; exit 1
fi
harness() {   # pdf expect(rebuilt|fallback)
  local f="$H/$1" line code
  line=$(limit "$OUT/robust" "$f" "$OUT/${1%.pdf}.docx" 2>/dev/null); code=$?
  if [ $code -ne 0 ]; then echo "FAIL $1: harness exit $code (crash or over ${LIMIT}s)"; rc=1; return; fi
  case "$2:$line" in
    rebuilt:*result=rebuilt*|fallback:*result=fallback*) ;;
    *) echo "FAIL $1: want $2, got: $line"; rc=1; return ;;
  esac
  # The detector stays inside its 3 s budget on every input.
  if ! echo "$line" | perl -ne 'exit(/detect_s=(\S+)/ && $1 < 4 ? 0 : 1)'; then echo "FAIL $1: detector too slow: $line"; rc=1; return; fi
  echo "PASS harness $1 ($line)"
}
for f in "$H"/hostile-*.pdf; do harness "$(basename "$f")" fallback; done
harness markup-ok.pdf rebuilt
harness markup-form.pdf rebuilt
# The signature page comes out as text with underlined tabs (blank fill-in lines), not a picture.
python3 - "$OUT/markup-form.docx" <<'PY' || rc=1
import sys, zipfile, re
x = zipfile.ZipFile(sys.argv[1]).read("word/document.xml").decode()
ok = "Authorized Signatory" in x and "Printed Name" in x and re.search(r'<w:u w:val="single"/></w:rPr><w:tab/>', x) and "Page picture" not in x
print("PASS form page as text with underlined tabs" if ok else "FAIL form page: not text with underlined tabs")
sys.exit(0 if ok else 1)
PY

# Through the app: no crash and no hang on any hostile file. Two are left out here because the
# ORDINARY path (PDFKit, unchanged since 3.5.1) fails on them in 3.5.1 too: a 1e30 pt page
# crashes it (hostile-markup-bigbox.pdf) and 50-way form fan-out keeps it busy for minutes
# (hostile-form-fanout.pdf). The harness above covers the redline side of both.
for f in "$H"/hostile-*.pdf; do
  b=$(basename "$f")
  case "$b" in hostile-markup-bigbox.pdf|hostile-form-fanout.pdf) continue ;; esac
  JACK_WORD_SELFTEST="$OUT/app-$b.docx" JACK_WORD_SELFTEST_PDF="$f" limit "$APP/Contents/MacOS/Jack" > "$OUT/app.txt" 2>&1; code=$?
  if [ $code -ge 128 ]; then echo "FAIL app $b: exit $code (crash or hang)"; cat "$OUT/app.txt"; rc=1; continue; fi
  if grep -q "Rebuilt from a Word review printout" "$OUT/app.txt"; then echo "FAIL app $b: rebuilt as a redline"; rc=1; continue; fi
  echo "PASS app $b (exit $code)"
done
exit $rc
