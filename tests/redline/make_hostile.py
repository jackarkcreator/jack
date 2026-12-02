#!/usr/bin/env python3
"""Writes the hostile and synthetic PDFs for tests/redline/run.sh into a folder (standard library only).

  make_hostile.py OUTDIR

Every file is made up and tiny. Each one once crashed or hung the review-printout scanner
(code review of the redline rebuild, findings 1 to 3), or checks a positive case:
  hostile-*.pdf   must not crash, must finish quickly, and must not be rebuilt as a redline
  markup-ok.pdf   a minimal review printout: must be rebuilt (proves the harness reaches the engine)
  markup-form.pdf a review printout whose second page is a signature block (borderless layout
                  table with blank fill-in lines): must be rebuilt with that page as text and
                  underlined tabs, not as a picture
"""
import os
import sys


def pdf(objs, fn):
    out = b"%PDF-1.4\n"
    offs = []
    for i, o in enumerate(objs):
        offs.append(len(out))
        out += b"%d 0 obj\n" % (i + 1) + o + b"\nendobj\n"
    x = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objs) + 1)
    for o in offs:
        out += b"%010d 00000 n \n" % o
    out += b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(objs) + 1, x)
    with open(fn, "wb") as f:
        f.write(out)


def stream(d, content):
    return d.replace(b">>", b" /Length %d >>" % len(content), 1) + b"\nstream\n" + content + b"\nendstream"


CAT = b"<< /Type /Catalog /Pages 2 0 R >>"
ONE = b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>"
HELV = b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"
BIG = b"1" + b"0" * 20 + b".0"          # 1e20: past every Int range the scanner converts to


def page(res, extra=b""):
    return b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources " + res + b" /Contents 4 0 R" + extra + b" >>"


TEXT = b"BT /F1 12 Tf 72 700 Td (Hello) Tj ET"


def markup_content(extra=b""):
    """A shrunk page with the grey balloon pane, one comment label and struck red text."""
    c = [b"0.949 g 400 118.8 212 554.4 re f",
         b"0 g BT /F1 7 Tf 410 640 Td (Commented [AB1]: Please check this.) Tj ET"]
    y = 600
    for k in range(6):
        c.append(b"0 g BT /F1 7 Tf 80 %d Td (This is ordinary body text on line %d of the page.) Tj ET" % (y, k))
        y -= 10
    c.append(b"1 0 0 rg BT /F1 7 Tf 80 %d Td (deleted words here) Tj ET" % y)
    c.append(b"1 0 0 rg 80 %.2f 60 0.5 re f" % (y + 2.5))
    y -= 10
    c.append(b"0 g BT /F1 7 Tf 80 %d Td (More ordinary text after the change.) Tj ET" % y)
    return b"\n".join(c) + b"\n" + extra


def form_content():
    """A signature block printed as a borderless table: a clip per cell, labels, blank lines."""
    c = [b"0.949 g 400 118.8 212 554.4 re f"]
    for k in range(40):                      # Word clips every table cell on its own
        c.append(b"q 60 %d 300 8 re W n Q" % (600 - 12 * k))
    y = 600
    for who in (b"FIRST PARTY", b"SECOND PARTY", b"THIRD PARTY"):
        c.append(b"0 g BT /F1 7 Tf 70 %d Td (%s) Tj ET" % (y, who))
        c.append(b"0 g BT /F1 7 Tf 150 %d Td (by:) Tj ET" % y)
        c.append(b"0 g 170 %.2f 120 0.36 re f" % (y - 1.5))          # signature line
        c.append(b"0 g 300 %.2f 60 0.36 re f" % (y - 1.5))           # date line
        y -= 12
        c.append(b"0 g BT /F1 7 Tf 170 %d Td (Authorized Signatory) Tj ET" % y)
        c.append(b"0 g BT /F1 7 Tf 300 %d Td (Date) Tj ET" % y)
        y -= 16
        c.append(b"0 g 170 %.2f 120 0.36 re f" % (y - 1.5))           # a line with nothing on it
        y -= 12
        c.append(b"0 g BT /F1 7 Tf 170 %d Td (Printed Name) Tj ET" % y)
        y -= 20
    return b"\n".join(c)


def main(out):
    os.makedirs(out, exist_ok=True)
    P = lambda n: os.path.join(out, n)
    font1 = b"<< /Font << /F1 5 0 R >> >>"
    # Finding 1: Int traps on PDF numbers.
    pdf([CAT, ONE, page(font1), stream(b"<< >>", TEXT),
         b"<< /Type /Font /Subtype /TrueType /BaseFont /Arial /FirstChar 5000000000 /LastChar 5000000001 /Widths [500 500] >>"],
        P("hostile-firstchar-huge.pdf"))
    pdf([CAT, ONE, page(font1), stream(b"<< >>", TEXT),
         b"<< /Type /Font /Subtype /TrueType /BaseFont /Arial /FirstChar 4294967295 /LastChar 4294967296 /Widths [500 500] >>"],
        P("hostile-firstchar-max.pdf"))
    pdf([CAT, ONE, page(font1), stream(b"<< >>", TEXT),
         b"<< /Type /Font /Subtype /TrueType /BaseFont /Arial /FirstChar 32 /LastChar 33 /Widths [500 500] /FontDescriptor 6 0 R >>",
         b"<< /Type /FontDescriptor /FontName /Arial /Flags " + BIG + b" /Ascent 900 /Descent -200 >>"],
        P("hostile-flags-huge.pdf"))
    pdf([CAT, ONE, page(font1), stream(b"<< >>", b"BT /F1 12 Tf " + BIG + b" Tr 72 700 Td (Hi) Tj ET"), HELV],
        P("hostile-tr-huge.pdf"))
    pdf([CAT, ONE, page(font1, b" /Annots [6 0 R]"), stream(b"<< >>", TEXT), HELV,
         b"<< /Type /Annot /Subtype /Text /Rect [100 100 120 120] /Contents (A note) /F " + BIG + b" >>"],
        P("hostile-annot-flags-huge.pdf"))
    pdf([CAT, ONE, page(b"<< /ColorSpace << /C1 [/ICCBased 5 0 R] >> >>"), stream(b"<< >>", b"/C1 cs 0 0 100 100 re f"),
         stream(b"<< /N " + BIG + b" >>", b"")],
        P("hostile-icc-n-huge.pdf"))
    pdf([CAT, ONE, page(b"<< /ColorSpace << /CSA [/CSB] /CSB [/CSA] >> >>"), stream(b"<< >>", b"/CSA cs 0 0 100 100 re f")],
        P("hostile-colorspace-cycle.pdf"))
    # Finding 2: sizes and coordinates far outside a page.
    pdf([CAT, ONE, page(font1), stream(b"<< >>", b"BT /F1 " + BIG + b" Tf 72 700 Td (Hi) Tj ET"), HELV], P("hostile-tf-huge.pdf"))
    pdf([CAT, ONE, page(font1), stream(b"<< >>", b"1000 0 0 1000 0 0 cm\n" * 40 + b"0 0 1 1 re f " + TEXT), HELV],
        P("hostile-cm-nested.pdf"))
    pdf([CAT, ONE, page(font1), stream(b"<< >>", markup_content(
        b"0 g BT /F1 1" + b"0" * 38 + b".0 Tf 0." + b"0" * 35 + b"1 Tz 80 500 Td (X) Tj ET")), HELV],
        P("hostile-markup-huge-glyph.pdf"))
    big = b"1" + b"0" * 30 + b".0"
    pdf([CAT, b"<< /Type /Pages /Kids [3 0 R 6 0 R 7 0 R] /Count 3 >>", page(font1), stream(b"<< >>", markup_content()), HELV,
         page(font1),
         b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 " + big + b" " + big + b"] /Resources << >> /Contents 4 0 R >>"],
        P("hostile-markup-bigbox.pdf"))
    # Finding 3: unbounded work.
    objs = [CAT, ONE, page(b"<< /XObject << /X 5 0 R >> >>"), stream(b"<< >>", b"/X Do")]
    depth, fan = 7, 50
    for k in range(depth):
        body = (b"/X Do\n" * fan) if k < depth - 1 else b"0 0 1 1 re f"
        res = (b"/Resources << /XObject << /X %d 0 R >> >>" % (5 + k + 1)) if k < depth - 1 else b""
        objs.append(stream(b"<< /Type /XObject /Subtype /Form /BBox [0 0 612 792] " + res + b" >>", body))
    pdf(objs, P("hostile-form-fanout.pdf"))
    n = 2000
    cmap = b"begincodespacerange <0000> <FFFF> endcodespacerange\n%d beginbfrange\n" % n + b"<0000> <FFFF> <0041>\n" * n + b"endbfrange\n"
    pdf([CAT, ONE, page(font1), stream(b"<< >>", b"BT /F1 12 Tf 72 700 Td <0041> Tj ET"),
         b"<< /Type /Font /Subtype /Type0 /BaseFont /X /Encoding /Identity-H /DescendantFonts [] /ToUnicode 6 0 R >>",
         stream(b"<< >>", cmap)], P("hostile-cmap-ranges.pdf"))
    w = b"[" + b"0 65535 500 " * 2000 + b"]"
    pdf([CAT, ONE, page(font1), stream(b"<< >>", b"BT /F1 12 Tf 72 700 Td <0041> Tj ET"),
         b"<< /Type /Font /Subtype /Type0 /BaseFont /X /Encoding /Identity-H /DescendantFonts [6 0 R] >>",
         b"<< /Type /Font /Subtype /CIDFontType2 /BaseFont /X /W " + w + b" >>"], P("hostile-width-ranges.pdf"))
    # Positive controls.
    pdf([CAT, ONE, page(font1), stream(b"<< >>", markup_content()), HELV], P("markup-ok.pdf"))
    pdf([CAT, b"<< /Type /Pages /Kids [3 0 R 6 0 R] /Count 2 >>", page(font1), stream(b"<< >>", markup_content()), HELV,
         b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R >> >> /Contents 7 0 R >>",
         stream(b"<< >>", form_content())], P("markup-form.pdf"))


if __name__ == "__main__":
    main(sys.argv[1])
