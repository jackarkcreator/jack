#!/usr/bin/env python3
"""Checks Jack's Save as Word output for the Word review-printout fixtures (standard library only).

  check_redline.py markup   out.docx   # word-markup-synthetic.pdf -> a real redline
  check_redline.py negative out.docx   # grey-sidebar-negative.pdf -> the ordinary output
  check_redline.py insert-only out.docx   # word-markup-insert-only.pdf -> insertions by PE

word-markup-synthetic.pdf was printed by Word for Mac with "All Markup" from a made-up
document: three reviewers, tracked insertions and deletions, a comment with a reply, a
comment wholly on deleted text, a comment across a page break, a link, black struck text,
a yellow highlight, a shaded table, an inserted and a deleted paragraph, three sections.

word-markup-insert-only.pdf was printed the same way from a made-up one-page document with a
single reviewer (PE) who only inserts text (nothing struck), two comments and a link.
"""
import re
import sys
import zipfile
from xml.dom import minidom

# (kind, reviewer, text) in document order; the reviewer is the balloon initials.
REVISIONS = [
    ("del", "AS", "It replaces every earlier draft. "),
    ("ins", "AS", "It starts on the first day of the month after signing. "),
    ("del", "BR", "forty"), ("ins", "BR", "forty-five"),
    ("del", "CM", "ten"), ("ins", "CM", "fifteen"),
    ("del", "AS", "Tools remain the property of the customer."),
    ("ins", "BR", "A new paragraph added by the second reviewer explains how disputes are first discussed in a meeting."),
    ("del", "CM", "A paragraph removed in full by the third reviewer about annual price reviews."),
    ("ins", "AS", "The plan lists every bed. "),
    ("del", "BR", "Bulbs are planted in October. "),
]
# (initials, text, is reply, anchored text starts with)
COMMENTS = [
    ("AS", "Should pruning be limited to the spring and autumn?", False, "including watering, pruning and seasonal planting"),
    ("BR", "Agreed, twice a year is enough.", True, "including watering, pruning and seasonal planting"),
    # Word hides a comment whose whole range is deleted, so the range is widened by one character.
    ("CM", "Why remove this sentence?", False, "Tools remain the property of the customer. R"),
    ("AS", "Include Saturdays?", False, "on weekdays"),
    ("BR", "Confirm the hours with the building manager.", False, "eight and five"),
    ("CM", "This clause runs over the page; please shorten it.", False, "The parties will review the schedule"),
]

INSERT_ONLY_REVISIONS = [
    ("ins", "PE", "In hot weather they also water in the evening. "),
    ("ins", "PE", "from the regional seed library "),
    ("ins", "PE", "Every volunteer signs the rota on the noticeboard so that no bed is missed during the holidays. "),
    ("ins", "PE", " and covered when heavy rain is expected"),
    ("ins", "PE", "Children may help with planting when an adult is present. "),
    ("ins", "PE", " and any changes are posted online"),
] + [("ins", "PE", "mostly ")] * 4
INSERT_ONLY_COMMENTS = [
    ("PE", "Added so the rota is not forgotten.", False, "Every volunteer signs the rota"),
    ("PE", "Who collects the branches?", False, "Fallen branches are cleared after storms."),
]


def walk(node, rev, out):
    for ch in node.childNodes:
        if ch.nodeType != 1:
            continue
        n = ch.localName
        if n in ("ins", "del") and ch.parentNode.localName != "rPr":
            walk(ch, (n, ch.getAttribute("w:author")), out)
        elif n in ("t", "delText"):
            out.append((rev, "t", "".join(x.data for x in ch.childNodes if x.nodeType == 3)))
        elif n == "tab" and ch.parentNode.localName == "r":
            out.append((rev, "t", "\t"))
        elif n == "commentRangeStart":
            out.append((rev, "cs", ch.getAttribute("w:id")))
        elif n == "commentRangeEnd":
            out.append((rev, "ce", ch.getAttribute("w:id")))
        elif n == "p":
            walk(ch, rev, out)
            out.append((rev, "p", ""))
        else:
            walk(ch, rev, out)


def main():
    mode, path = sys.argv[1], sys.argv[2]
    z = zipfile.ZipFile(path)
    doc = minidom.parseString(z.read("word/document.xml"))
    seq = []
    walk(doc.documentElement, None, seq)
    fails = []
    if mode == "negative":
        if doc.getElementsByTagName("w:ins") or doc.getElementsByTagName("w:del") or "word/comments.xml" in z.namelist():
            fails.append("the ordinary path must not write tracked changes or comments")
    else:
        want_revs, want_comments = (INSERT_ONLY_REVISIONS, INSERT_ONLY_COMMENTS) if mode == "insert-only" else (REVISIONS, COMMENTS)
        spans = []
        for rev, kind, v in seq:
            if kind == "t" and rev:
                if spans and tuple(spans[-1][:2]) == rev and not spans[-1][3]:
                    spans[-1][2] += v
                else:
                    spans.append([rev[0], rev[1], v, False])
            elif (kind == "t" and v.strip() and not rev) or kind == "p":
                if spans:
                    spans[-1][3] = True
        got = [(k, a, t) for k, a, t, _ in spans]
        if got != want_revs:
            fails.append("tracked changes differ:\n  want %r\n  got  %r" % (want_revs, got))
        if doc.getElementsByTagName("w:ins") and any(e.getAttribute("w:date") for e in doc.getElementsByTagName("w:ins")):
            fails.append("a tracked change carries a date (a printout has none)")
        anchor, open_, order = {}, set(), []
        for rev, kind, v in seq:
            if kind == "cs":
                open_.add(v); order.append(v); anchor.setdefault(v, "")
            elif kind == "ce":
                open_.discard(v)
            elif kind == "t":
                for c in open_:
                    anchor[c] += v
        cm = minidom.parseString(z.read("word/comments.xml"))
        ex = minidom.parseString(z.read("word/commentsExtended.xml"))
        parent = {e.getAttribute("w15:paraId"): e.getAttribute("w15:paraIdParent") for e in ex.getElementsByTagName("w15:commentEx")}
        info = {}
        for c in cm.getElementsByTagName("w:comment"):
            ps = c.getElementsByTagName("w:p")
            text = " ".join("".join(t.firstChild.data for t in p.getElementsByTagName("w:t") if t.firstChild) for p in ps).strip()
            info[c.getAttribute("w:id")] = (c.getAttribute("w:initials"), text, bool(parent.get(ps[-1].getAttribute("w14:paraId"))))
        got_c = [info[i] + (re.sub(r"\s+", " ", anchor[i]).strip(),) for i in order]
        if len(got_c) != len(want_comments):
            fails.append("comments: want %d, got %d" % (len(want_comments), len(got_c)))
        for want, have in zip(want_comments, got_c):
            if want[:3] != have[:3] or not have[3].startswith(want[3]):
                fails.append("comment differs:\n  want %r\n  got  %r" % (want, have[:3] + (have[3][:60],)))
    print("FAIL\n" + "\n".join(fails) if fails else "PASS %s %s" % (mode, path))
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
