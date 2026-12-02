// RedlineRebuildEngine — Save as Word for a PDF printed from Word with "All Markup" showing.
//
// Such a printout is not a scan: every page is the document page shrunk to the left, with a
// grey balloon pane on the right. Tracked changes are drawn in each reviewer's colour (a
// strike through deleted text, an underline under inserted text), comment ranges are pale
// fills in the reviewer's tint, and the balloons hold the comment text. This engine reads all
// of that back from the page content (RedlineScanner) and writes a real Word redline: w:ins /
// w:del runs, comments with replies, the header picture, a PAGE / NUMPAGES footer, one Word
// page per PDF page. Pages that are pictures or tables come across as full-page pictures.
//
// Nothing here is tuned to one document: author colours are discovered (a colour counts only
// if its own strike / underline marks run under its text), names are the balloon initials
// (never invented), no dates are written, page classes come from page content, and comments
// are matched to highlight ranges page by page with checks. Any doubt about the whole document
// throws RedlineError, and Save as Word falls back to its ordinary path with the reason.
import AppKit
import PDFKit
import ImageIO

struct RedlineError: Error { let reason: String; init(_ r: String) { reason = r } }

struct RedlineSummary {
    var pages = 0
    var textPages = 0
    var picturePages = 0
    var tablePages = 0
    var insertions = 0
    var deletions = 0
    var reviewers: [String] = []
    var comments = 0
    var replies = 0
    var approximateComments = 0
    var notes = 0
    var markupNotes = 0
    var formattingBalloons = 0
    var words = 0
    var readback: Double = 0
    var bytes = 0
    var debug: [String] = []

    var line: String {
        var s = "Rebuilt from a Word review printout: \(pages) page(s), \(insertions + deletions) tracked change(s)"
        if !reviewers.isEmpty { s += " by \(reviewers.joined(separator: ", "))" }
        s += " · \(comments) comment(s)"
        if replies > 0 { s += ", \(replies) repl\(replies == 1 ? "y" : "ies")" }
        if approximateComments > 0 { s += " (\(approximateComments) placed approximately)" }
        if picturePages > 0 { s += " · \(picturePages) page(s) kept as pictures" + (tablePages > 0 ? " (\(tablePages) table page(s))" : "") }
        if formattingBalloons > 0 { s += " · \(formattingBalloons) formatting note(s) left out" }
        s += String(format: " · read-back %.1f%%", readback * 100)
        s += " · Check the tracked changes against the PDF before relying on them."
        return s
    }
}

// MARK: - Detector

enum MarkupPrintDetector {

    /// The grey balloon pane: a flat grey fill (≈0.949), wider than 150 pt, on the right half
    /// of the sheet, vertically centred, as tall as the shrunk page (scale 0.55 to 0.90).
    static func pane(_ raw: RLRawPage) -> CGRect? {
        for p in raw.paints where p.fill {
            let r = (p.fc >> 16) & 255, g = (p.fc >> 8) & 255, b = p.fc & 255
            guard abs(r - g) <= 2, abs(g - b) <= 2, abs(r - 242) <= 5 else { continue }
            let rect = CGRect(x: p.x0, y: p.y0, width: p.x1 - p.x0, height: p.y1 - p.y0)
            guard rect.width > 150, rect.minX > raw.width * 0.5, rect.maxX <= raw.width + 1 else { continue }
            let s = rect.height / raw.height
            guard s > 0.55, s < 0.90, abs(rect.midY - raw.height / 2) < raw.height * 0.03 else { continue }
            return rect
        }
        return nil
    }

    /// Wall-clock budget for the first look. It runs on every PDF that reaches Save as Word
    /// (sheet open, Convert card, export), always off the main thread; the fixture's six pages
    /// take about 0.1 s. Over budget, too many operators / forms / CMap codes, or cancelled:
    /// "not a review printout", and the ordinary path runs.
    static let budgetSeconds: TimeInterval = 3

    /// Cheap first look (first pages only). The engine confirms with the whole document and
    /// throws if the deeper signs (balloon labels or reviewer colours) are missing.
    static func looksLikeMarkupPrint(_ doc: CGPDFDocument, cancelled: (() -> Bool)? = nil) -> Bool {
        let n = doc.numberOfPages
        guard n > 0 else { return false }
        let ctx = RLContext(seconds: budgetSeconds, cancelled: cancelled)
        var signal = false
        for i in 1...min(6, n) {
            guard let page = doc.page(at: i), let raw = try? RedlineScanner.scan(page, ctx) else { return false }
            guard let pane = pane(raw) else { if i <= 2 { return false } else { continue } }
            // Review signs: a comment label in the pane ("Commented [AB1]:"), or text struck
            // through in its own reviewer colour. A grey sidebar with a border line and a
            // coloured underlined link is neither (change bars and underlines alone never count).
            if !signal {
                let paneText = raw.glyphs.filter { ($0.x0 + $0.x1) / 2 >= pane.minX }.map { $0.t }.joined()
                if paneText.range(of: "\\[\\p{Lu}{1,5}\\d+(R\\d+)?\\]:", options: .regularExpression) != nil { signal = true }
                else if struckInOwnColour(raw, left: pane.minX) >= 3 { signal = true }
            }
            if i > 2 { if signal { return true } else { continue } }
            let s = pane.height / raw.height
            // Body text sits left of the pane, and its sizes divided by the scale land on half-points.
            let body = raw.glyphs.filter { ($0.x0 + $0.x1) / 2 < pane.minX && !$0.t.trimmingCharacters(in: .whitespaces).isEmpty }
            if i == 1 && body.count < 20 { return false }
            if !body.isEmpty {
                let onGrid = body.filter { g in let z = g.size / s * 2; return abs(z - z.rounded()) < 0.08 }.count
                if Double(onGrid) / Double(body.count) < 0.9 { return false }
            }
        }
        return signal
    }

    /// Chromatic body glyphs with a thin rule of the same colour through their middle band.
    static func struckInOwnColour(_ raw: RLRawPage, left paneX: CGFloat) -> Int {
        typealias E = RedlineRebuildEngine
        let rules = raw.paints.filter { p in
            let c = p.fill ? p.fc : p.sc
            return p.x1 < paneX && p.y1 - p.y0 < 1.2 && p.x1 - p.x0 > 0.3 && E.chroma(c) > 0.25
        }
        guard !rules.isEmpty else { return 0 }
        var n = 0
        for g in raw.glyphs where (g.x0 + g.x1) / 2 < paneX && E.chroma(g.color) > 0.25 && !g.t.trimmingCharacters(in: .whitespaces).isEmpty {
            let cx = (g.x0 + g.x1) / 2, h = g.oy - g.y0
            if rules.contains(where: { r in
                let ym = (r.y0 + r.y1) / 2
                return r.x0 - 0.3 <= cx && cx <= r.x1 + 0.3 && g.oy - 0.85 * h < ym && ym < g.oy - 0.15 * h && E.near(r.fill ? r.fc : r.sc, g.color)
            }) { n += 1; if n >= 3 { return n } }
        }
        return n
    }
}

// MARK: - Engine

enum RedlineRebuildEngine {

    // One character in mapped page points (top-left origin of the ORIGINAL, unshrunk page).
    final class Ch {
        var t: String
        var x0, x1, top, oy: CGFloat
        var z: CGFloat
        var color: Int
        var font: RLFont
        var st = false, ul = false
        var ulc: Int? = nil, stc: Int? = nil
        var hl: Int? = nil
        var rev: RedlineRevision? = nil
        var synthetic = false
        init(t: String, x0: CGFloat, x1: CGFloat, top: CGFloat, oy: CGFloat, z: CGFloat, color: Int, font: RLFont) {
            self.t = t; self.x0 = x0; self.x1 = x1; self.top = top; self.oy = oy; self.z = z; self.color = color; self.font = font
        }
        func copy() -> Ch {
            let c = Ch(t: t, x0: x0, x1: x1, top: top, oy: oy, z: z, color: color, font: font)
            c.st = st; c.ul = ul; c.ulc = ulc; c.stc = stc; c.hl = hl; c.rev = rev; c.synthetic = synthetic
            return c
        }
        var blank: Bool { t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    final class Seg { var chars: [Ch] = []; var y: CGFloat { chars[0].oy }; var x0: CGFloat { chars[0].x0 } }

    final class VLine {
        var y: CGFloat = 0
        var segs: [Seg] = []
        var chars: [Ch] = []
        var x0: CGFloat = 0, x1: CGFloat = 0
        var blank = false
        var size: CGFloat = 11
        var pitch: CGFloat = 12
        var labelX: CGFloat? = nil
        var fills: [CGRect] = []         // fill-in rules on this line (form pages)
        var text: String { chars.map { $0.t }.joined() }
    }

    final class Para { var lines: [VLine] = []; var hang = false; var left: CGFloat = 0 }

    struct Rule { var r: CGRect; var c: Int }

    enum Kind { case text, picture, table, foreign }

    final class Page {
        let index: Int
        let raw: RLRawPage
        var pane: CGRect?
        var s: CGFloat = 1, x0: CGFloat = 0, y0: CGFloat = 0
        var group = -1
        var kind = Kind.picture
        var bodySegs: [Seg] = []         // sheet coordinates until mapped
        var paneLines: [VLine] = []
        var lines: [VLine] = []          // body visual lines, mapped
        var footerLines: [VLine] = []
        var paras: [Para] = []
        var rules: [Rule] = []
        var hls: [Rule] = []
        var boxes: [(r: CGRect, fill: Int?, stroke: Int?)] = []   // balloon boxes, mapped
        var images: [CGRect] = []        // mapped
        var verticals = 0                // thin vertical rules in the body: table grid evidence
        var shading = 0                  // grey cell fills in the body: table evidence
        var form = false                 // labels and fill-in lines: rebuilt as text with underlined tabs
        init(_ i: Int, _ r: RLRawPage) { index = i; raw = r }
        var W: CGFloat { raw.width }
        var H: CGFloat { raw.height }
    }

    struct Options { var matchPages = true }

    /// Wall-clock budget for scanning every page of a review printout (the fixture's 40 pages
    /// take well under a second); over it, the export falls back to the ordinary path.
    static let scanBudgetSeconds: TimeInterval = 60

    // MARK: Entry

    static func rebuild(_ doc: PDFDocument, to url: URL, title: String, options: Options = Options(),
                        progress: ((Int, Int) -> Void)? = nil, cancelled: (() -> Bool)? = nil) throws -> RedlineSummary {
        guard let cg = doc.documentRef else { throw RedlineError("the PDF could not be read page by page") }
        var sum = RedlineSummary()
        let n = cg.numberOfPages
        sum.pages = n
        var pages: [Page] = []
        // One budget and font cache for the whole document (fonts are shared across pages).
        let ctx = RLContext(seconds: scanBudgetSeconds, cancelled: cancelled)
        for i in 1...max(1, n) {
            progress?(i - 1, n)
            if cancelled?() == true { throw CancellationError() }
            guard let pg = cg.page(at: i) else { throw RedlineError("page \(i) could not be read") }
            let p = Page(i - 1, try RedlineScanner.scan(pg, ctx))
            // Text the scanner had to drop (a size past 2000 pt, a box off any page) is text this
            // rebuild cannot place: the ordinary path handles the file instead.
            if p.raw.dropped > 0 { throw RedlineError("page \(i) has text of an impossible size or position") }
            p.pane = MarkupPrintDetector.pane(p.raw)
            pages.append(p)
        }
        guard pages.contains(where: { $0.pane != nil }) else { throw RedlineError("no balloon pane found") }

        // 1. Geometry: scale, top and horizontal origin per group of pages printed alike.
        try geometry(pages)
        // 2. Characters and marks in page points.
        for p in pages { try map(p) }
        // 3. Page classes.
        for p in pages { classify(p, &sum) }
        let textPages = pages.filter { $0.kind == .text }
        guard !textPages.isEmpty else { throw RedlineError("no page with editable text") }
        // 4. Reviewer colours, then revision marks.
        let balloons = readBalloons(pages, &sum)
        if balloons.contains(where: { $0.deletedBalloon }) { throw RedlineError("deletions are shown in balloons, not in the text") }
        let authors = discoverAuthors(textPages, balloons)
        guard !authors.isEmpty || balloons.contains(where: { $0.label != nil }) else {
            throw RedlineError("no reviewer colours or comment balloons found")
        }
        sum.reviewers = authors.map { $0.name }
        for p in textPages { markRevisions(p, authors) }
        // 5. Footer (repeated bottom lines), then paragraphs.
        let footer = detectFooters(pages)
        // Blank lines in the header and footer bands are leftovers of those bands, not body.
        for p in textPages { p.lines = p.lines.filter { l in !p.footerLines.contains { $0 === l } && !(l.blank && (l.y < p.H * 0.15 || l.y > p.H * 0.88)) } }
        var sections = makeSections(pages)
        for sec in sections where sec.kind == .text {
            for p in sec.pages { p.paras = p.form ? formParas(p) : paragraphs(p, right: p.W - sec.R) }
        }
        if cancelled?() == true { throw CancellationError() }
        // 6. Comments: highlight ranges matched to balloons page by page.
        var comments: [RedlineComment] = []
        var markers: [ObjectIdentifier: [(Bool, Int)]] = [:]       // (isStart, id)
        var pictureMarkers: [Int: [Int]] = [:]                      // page index -> comment ids
        assignComments(pages, balloons, authors, &comments, &markers, &pictureMarkers, &sum)
        // 7. Build the model.
        var model = RedlineDocModel()
        model.title = title
        try build(doc, pages, &sections, footer, comments, markers, pictureMarkers, &model, &sum, options)
        if cancelled?() == true { throw CancellationError() }
        // 8. Validate, write to a temp file, read back, then move into place.
        let parts = DocxWriter.redlineParts(model)
        try RedlineValidator.validate(parts)
        let written = model.paragraphs.map { p in p.items.compactMap { it -> String? in if case .text(let t, _, _) = it { return t } else { return nil } }.joined() }
        let want = RedlineValidator.tokens(written.joined(separator: " "))
        let got = RedlineValidator.documentWords(parts)
        sum.words = want.count
        sum.readback = RedlineValidator.inOrderRatio(want, got)
        guard sum.readback >= 0.999, got.count >= want.count else { throw RedlineError(String(format: "read-back %.1f%%", sum.readback * 100)) }
        // The temp file goes in the system's replacement folder for that volume (not the
        // user's folder), and is removed on every path out of here, error or not.
        let fm = FileManager.default
        let scratch = try? fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                  appropriateFor: url.deletingLastPathComponent(), create: true)
        let tmp = (scratch ?? url.deletingLastPathComponent()).appendingPathComponent(".jack-redline-\(UUID().uuidString).docx")
        defer {
            try? fm.removeItem(at: tmp)
            if let scratch { try? fm.removeItem(at: scratch) }
        }
        do { try DocxWriter.writeRedline(parts, to: tmp) } catch { throw RedlineError("the Word file could not be written") }
        // Another reader must open it too (smoke test only; it does not know tracked changes).
        if RedlineValidator.opens(tmp) == false { throw RedlineError("the rebuilt file did not open") }
        sum.bytes = (try? fm.attributesOfItem(atPath: tmp.path)[.size] as? Int) ?? 0
        // Atomic: an existing file at `url` is swapped, never deleted first.
        do {
            if fm.fileExists(atPath: url.path) { _ = try fm.replaceItemAt(url, withItemAt: tmp) }
            else { try fm.moveItem(at: tmp, to: url) }
        } catch { throw RedlineError("the Word file could not be saved") }
        progress?(n, n)
        return sum
    }

    // MARK: 1. Geometry

    static func sheetSegments(_ glyphs: [RLGlyph]) -> [Seg] {
        // Lines from boxes, in stream order: a new segment on a baseline change, a backward jump
        // or a gap wider than an em; a synthetic space where the gap is over 0.15 em.
        var segs: [Seg] = []
        var cur: Seg? = nil
        var prev: RLGlyph? = nil
        for g in glyphs {
            let ch = Ch(t: g.t, x0: g.x0, x1: g.x1, top: g.y0, oy: g.oy, z: g.size, color: g.color, font: g.font)
            if let p = prev, let c = cur {
                let em = max(1, p.size)
                let gap = g.x0 - p.x1
                if abs(g.oy - p.oy) > max(0.5, 0.15 * em) || gap < -0.5 * em || gap > 1.0 * em {
                    segs.append(c); cur = Seg()
                } else if gap > 0.15 * em && !ch.blank && !(c.chars.last?.blank ?? true) {
                    let sp = c.chars.last!.copy()
                    sp.t = " "; sp.x0 = p.x1; sp.x1 = g.x0; sp.synthetic = true
                    c.chars.append(sp)
                }
            } else { cur = Seg() }
            if ch.blank { ch.t = " " }
            cur!.chars.append(ch)                  // runs of real spaces are kept: the document has them
            prev = g
        }
        if let c = cur, !c.chars.isEmpty { segs.append(c) }
        return segs.filter { !$0.chars.isEmpty }
    }

    static func visualLines(_ segs: [Seg]) -> [VLine] {
        let sorted = segs.sorted { a, b in
            let ya = (a.y * 2).rounded() / 2, yb = (b.y * 2).rounded() / 2
            return ya != yb ? ya < yb : a.x0 < b.x0
        }
        var out: [VLine] = []
        for s in sorted {
            if let v = out.last, abs(v.y - s.y) < 1.5 { v.segs.append(s) }
            else { let v = VLine(); v.y = s.y; v.segs = [s]; out.append(v) }
        }
        for v in out {
            v.segs.sort { $0.x0 < $1.x0 }
            var chars: [Ch] = []
            for (i, s) in v.segs.enumerated() {
                if i > 0, let prev = chars.last {
                    let gap = s.chars[0].x0 - prev.x1
                    let j = prev.copy()
                    j.t = gap > 4 ? "\t" : " "; j.x0 = prev.x1; j.x1 = s.chars[0].x0
                    j.st = false; j.ul = false; j.rev = nil; j.hl = nil; j.synthetic = true
                    chars.append(j)
                }
                chars.append(contentsOf: s.chars)
            }
            v.chars = chars
            v.x0 = chars[0].x0
            let ink = chars.filter { !$0.blank }
            v.x1 = ink.last?.x1 ?? chars.last!.x1
            v.blank = ink.isEmpty
            v.size = chars.map { $0.z }.max() ?? 11
            v.pitch = chars.map { pitchFactor(family($0.font)) * $0.z }.max() ?? 12
            if v.segs.count >= 2 {
                let lab = v.segs[0].chars.map { $0.t }.joined().trimmingCharacters(in: .whitespaces)
                if lab.count <= 4, let last = lab.last, ".):".contains(last) || lab == "\u{2610}" || lab == "\u{2612}" {
                    v.labelX = v.segs[1].chars[0].x0
                }
            }
        }
        return out
    }

    static func geometry(_ pages: [Page]) throws {
        // Groups: pages with the same pane (scale and top) were printed with the same layout.
        var keys: [(CGFloat, CGFloat)] = []
        for p in pages {
            guard let pane = p.pane else { continue }
            p.s = pane.height / p.H
            p.y0 = pane.minY
            if let k = keys.firstIndex(where: { abs($0.0 - p.s) < 0.002 && abs($0.1 - p.y0) < 1 }) { p.group = k }
            else { keys.append((p.s, p.y0)); p.group = keys.count - 1 }
            let body = p.raw.glyphs.filter { ($0.x0 + $0.x1) / 2 < pane.minX }
            p.bodySegs = sheetSegments(body)
        }
        var anchored: [CGFloat?] = []
        for g in 0..<keys.count {
            let gp = pages.filter { $0.group == g }
            // Anchor: a centred line in the bottom (else top) band repeated on 3+ pages of the
            // group. x0 = its centre minus half the page width at scale. No anchor: centre the ink.
            var x0: CGFloat? = nil
            for band in [0, 1] {
                var byKey: [String: [CGFloat]] = [:]
                for p in gp {
                    for v in visualLines(p.bodySegs) where !v.blank {
                        let rel = (v.y - p.y0) / (p.H * p.s)
                        guard band == 0 ? rel > 0.86 : rel < 0.14 else { continue }
                        let key = v.text.replacingOccurrences(of: "[0-9]+", with: "#", options: .regularExpression).trimmingCharacters(in: .whitespaces)
                        let ink = v.chars.filter { !$0.blank }
                        byKey[key, default: []].append((ink.first!.x0 + ink.last!.x1) / 2)
                    }
                }
                let need = min(3, gp.count)
                if need >= 2, let best = byKey.filter({ $0.value.count >= need }).max(by: { $0.value.count < $1.value.count }) {
                    let c = best.value.sorted()[best.value.count / 2]
                    x0 = c - gp[0].W / 2 * gp[0].s
                    break
                }
            }
            anchored.append(x0)
        }
        // No anchor: Word places the shrunk page at the same left offset for every layout of one
        // printout (measured: within 0.1 pt across three layouts), so borrow an anchored group's.
        // None at all: the sheet's left edge.
        let known = anchored.compactMap { $0 }.sorted()
        let fallback = known.isEmpty ? 0 : known[known.count / 2]
        for g in 0..<keys.count { for p in pages where p.group == g { p.x0 = anchored[g] ?? fallback } }
    }

    // MARK: 2. Mapping

    static func map(_ p: Page) throws {
        guard let pane = p.pane else { return }
        let s = p.s, x0 = p.x0, y0 = p.y0
        func X(_ x: CGFloat) -> CGFloat { (x - x0) / s }
        func Y(_ y: CGFloat) -> CGFloat { (y - y0) / s }
        func mapChars(_ segs: [Seg]) {
            for sg in segs { for c in sg.chars { c.x0 = X(c.x0); c.x1 = X(c.x1); c.top = Y(c.top); c.oy = Y(c.oy); c.z = (c.z / s * 2).rounded() / 2 } }
        }
        let page = CGRect(x: 0, y: 0, width: p.W, height: p.H).insetBy(dx: -2, dy: -2)
        mapChars(p.bodySegs)
        // Word sizes stop at 1638 pt; a glyph past that or far off the page is not a printout.
        for sg in p.bodySegs { for c in sg.chars {
            guard c.z > 0, c.z <= 1638, [c.x0, c.x1, c.top, c.oy].allSatisfy({ $0.isFinite && abs($0) <= 100_000 }) else {
                throw RedlineError("page \(p.index + 1) has text of an impossible size or position")
            }
        } }
        p.bodySegs = p.bodySegs.filter { page.contains(CGPoint(x: $0.chars[0].x0, y: $0.chars[0].oy)) }
        let paneGlyphs = p.raw.glyphs.filter { ($0.x0 + $0.x1) / 2 >= pane.minX }
        let ps = sheetSegments(paneGlyphs)
        mapChars(ps)
        p.paneLines = visualLines(ps)
        for d in p.raw.paints {
            let col = d.fill ? d.fc : d.sc
            let r = CGRect(x: X(d.x0), y: Y(d.y0), width: (d.x1 - d.x0) / s, height: (d.y1 - d.y0) / s)
            if d.x0 >= pane.minX - 1 {
                if r.width > 60 && r.height > 4 && d.x1 - d.x0 < pane.width + 1 {     // balloon box: tint fill and/or reviewer stroke
                    if let k = p.boxes.firstIndex(where: { abs($0.r.minX - r.minX) < 0.5 && abs($0.r.minY - r.minY) < 0.5 && abs($0.r.maxY - r.maxY) < 0.5 }) {
                        if d.fill { p.boxes[k].fill = d.fc }
                        if d.stroke { p.boxes[k].stroke = d.sc }
                    } else { p.boxes.append((r, d.fill ? d.fc : nil, d.stroke ? d.sc : nil)) }
                }
                continue
            }
            guard !d.dash, page.intersects(r) else { continue }
            let hSheet = d.y1 - d.y0, wSheet = d.x1 - d.x0
            if d.fill && hSheet > 5 && wSheet > 1 { p.hls.append(Rule(r: r, c: d.fc)) }
            else if hSheet < 1.2 && wSheet > 0.3 { p.rules.append(Rule(r: r, c: col)) }
            else if wSheet < 1.5 && hSheet > 3 { p.verticals += 1 }
            if d.fill && hSheet > 5 && wSheet > 5 && chroma(d.fc) < 0.05 {
                let (rr, _, _) = rgb(d.fc)
                if rr < 0.97 { p.shading += 1 }
            }
        }
        p.images = p.raw.images.filter { $0.minX < pane.minX }.map { CGRect(x: X($0.minX), y: Y($0.minY), width: $0.width / s, height: $0.height / s) }
        p.lines = visualLines(p.bodySegs)
        annotate(p)
    }

    /// attrs.py: strike = a rule through 15–85% of the glyph height above the baseline;
    /// underline = a rule just under the baseline; highlight = a fill behind the glyph.
    static func annotate(_ p: Page) {
        for v in p.lines {
            for ch in v.chars where !ch.synthetic || ch.t == " " {
                let cx = (ch.x0 + ch.x1) / 2, h = ch.oy - ch.top
                for z in p.rules where z.r.minX - 0.3 <= cx && cx <= z.r.maxX + 0.3 {
                    let ym = z.r.midY
                    if ch.oy - 0.85 * h < ym && ym < ch.oy - 0.15 * h { ch.st = true; ch.stc = z.c }
                    else if ch.oy - 0.15 * h <= ym && ym < ch.oy + 0.35 * h + 1.5 { ch.ul = true; ch.ulc = z.c }
                }
                for b in p.hls where b.r.minX - 0.5 <= cx && cx <= b.r.maxX + 0.5 {
                    let my = (ch.top + ch.oy) / 2
                    if b.r.minY - 1 <= my && my <= b.r.maxY + 1 { ch.hl = b.c }
                }
            }
        }
    }

    // MARK: 3. Page classes

    static func classify(_ p: Page, _ sum: inout RedlineSummary) {
        defer {
            switch p.kind { case .text: sum.textPages += 1; case .table: sum.tablePages += 1; sum.picturePages += 1; default: sum.picturePages += 1 }
        }
        guard p.pane != nil else { p.kind = .foreign; return }
        let ink = p.lines.filter { $0.y < p.H * 0.88 }.flatMap { $0.chars }.filter { !$0.blank }
        let area = p.W * p.H
        let bigImage = p.images.contains { $0.width * $0.height > 0.4 * area }
        let pictureArea = p.images.reduce(CGFloat(0)) { $0 + $1.width * $1.height }
        if ink.count < 10 || bigImage || pictureArea > 0.5 * area { p.kind = .picture; return }
        // Tables: many rows of three or more separate runs of words, or a page of clip cells.
        let rows = p.lines.filter { !$0.blank && $0.y < p.H * 0.88 }
        guard rows.count >= 6 else { p.kind = .text; return }
        let tabular = rows.filter { v in
            var segs = 0; var lastX: CGFloat? = nil
            for c in v.chars where !c.blank { if lastX == nil || c.x0 - lastX! > max(10, v.size * 1.2) { segs += 1 }; lastX = c.x1 }
            return segs >= 3
        }.count
        let clipsPerRow = Double(p.raw.clips) / Double(rows.count)
        // A table cell is clipped on its own: Word prints a table with a clip per cell, body text with one per page.
        if Double(tabular) / Double(rows.count) > 0.45 || (clipsPerRow > 2.5 && p.raw.clips >= 30) {
            // A borderless layout table of labels and blank fill-in lines (a signature block) is
            // a form people type on: text with underlined tabs. One with a grid, shading or no
            // blank lines is a real table and stays a picture.
            p.kind = p.verticals == 0 && p.shading == 0 && blankFillIns(p) >= 2 ? .text : .table
            p.form = p.kind == .text
        } else { p.kind = .text }
    }

    /// Black / grey horizontal rules at least 18 pt long in the body: fill-in lines (reviewer
    /// underlines are chromatic and stay revision marks).
    static func fillInRules(_ p: Page) -> [CGRect] {
        p.rules.filter { $0.r.width >= 18 && chroma($0.c) <= 0.25 && $0.r.midY > p.H * 0.08 && $0.r.midY < p.H * 0.88 }.map { $0.r }
    }

    /// Fill-in rules with mostly nothing written on them.
    static func blankFillIns(_ p: Page) -> Int {
        fillInRules(p).filter { r in
            var ink: CGFloat = 0
            for v in p.lines where abs(v.y - r.midY) < max(6, v.size) {
                for c in v.chars where !c.blank && (c.x0 + c.x1) / 2 >= r.minX && (c.x0 + c.x1) / 2 <= r.maxX { ink += c.x1 - c.x0 }
            }
            return ink < 0.5 * r.width
        }.count
    }

    /// Form page: one paragraph per visual line, plus a line for each row of fill-in rules
    /// with nothing on it. Rules sitting just under a line's baseline belong to that line.
    static func formParas(_ p: Page) -> [Para] {
        var lines = p.lines
        var loose: [CGRect] = []
        for r in fillInRules(p) {
            // A line of text, or a line of only spaces (Word's empty table row), just above it.
            let near = lines.filter { r.midY >= $0.y - 0.2 * $0.size && r.midY <= $0.y + 0.5 * $0.size + 1.5 }
            if let v = (near.filter { !$0.blank }.isEmpty ? near : near.filter { !$0.blank })
                .min(by: { abs($0.y - r.midY) < abs($1.y - r.midY) }) { v.fills.append(r) } else { loose.append(r) }
        }
        let ref = lines.first { !$0.blank }
        for r in loose.sorted(by: { $0.midY < $1.midY }) {
            if let v = lines.first(where: { $0.chars.allSatisfy { $0.synthetic } && abs($0.y - (r.midY - 2)) < 1.5 }) { v.fills.append(r); continue }
            guard let ref, let c0 = ref.chars.first(where: { !$0.blank }) else { continue }
            let v = VLine()
            v.y = r.midY - 2; v.size = ref.size; v.pitch = ref.pitch; v.blank = true
            let t = Ch(t: "\t", x0: r.minX, x1: r.minX, top: v.y - c0.z, oy: v.y, z: c0.z, color: 0, font: c0.font)
            t.synthetic = true
            v.chars = [t]; v.x0 = r.minX; v.x1 = r.minX; v.fills = [r]
            lines.append(v)
        }
        lines.sort { $0.y < $1.y }
        return lines.map { v in let pa = Para(); pa.lines = [v]; pa.left = v.x0; return pa }
    }

    /// A form line as characters with tabs: text segments go to tab stops at their x, and a
    /// fill-in rule becomes underlined tabs across its span. Every original character is kept
    /// (comment markers sit on them); joiners between segments become the tabs.
    static func formLine(_ v: VLine, _ L: CGFloat, marked: (Ch) -> Bool) -> (chars: [Ch], stops: [CGFloat]) {
        var fills: [CGRect] = []
        for r in v.fills.sorted(by: { $0.minX < $1.minX }) {
            if let l = fills.last, r.minX <= l.maxX + 1 { fills[fills.count - 1] = l.union(r) } else { fills.append(r) }
        }
        func underlined(_ a: CGFloat, _ b: CGFloat) -> Bool { let m = (a + b) / 2; return fills.contains { $0.minX - 1 <= m && m <= $0.maxX + 1 } }
        // Segments and the joiners between them, from the line's characters.
        var segs: [(x0: CGFloat, x1: CGFloat, chars: [Ch])] = []
        var joiners: [Ch?] = []
        if !v.segs.isEmpty {
            var k = 0
            for (i, sg) in v.segs.enumerated() {
                var j: Ch? = nil
                if i > 0, k < v.chars.count, v.chars[k].synthetic { j = v.chars[k]; k += 1 }
                let n = min(sg.chars.count, v.chars.count - k)
                var cs = Array(v.chars[k..<(k + n)]); k += n
                // Trailing spaces of a label run into the fill-in line after it: Word would
                // push the next tab past its stop. Left out (unless a comment mark sits there).
                while cs.count > 1, let last = cs.last, last.blank, !marked(last) { cs.removeLast() }
                let ink = cs.filter { !$0.blank }
                segs.append(((ink.first ?? cs.first)?.x0 ?? sg.x0, (ink.last ?? cs.last)?.x1 ?? sg.x0, cs))
                joiners.append(j)
            }
        }
        // Word prints the spaces at the start of a table cell as a segment of their own: no
        // stop for those (unless a comment mark sits on one; then it is kept as text).
        let kept = segs.indices.filter { k in
            !segs[k].chars.allSatisfy { $0.blank } || segs[k].chars.contains(where: marked) || joiners[k].map(marked) == true
        }
        var points: [(x: CGFloat, seg: Int?)] = kept.map { (segs[$0].x0, $0) }
        for r in fills {
            for x in [r.minX, r.maxX] where !kept.contains(where: { x > segs[$0].x0 - 1 && x < segs[$0].x1 + 1 }) { points.append((x, nil)) }
        }
        points.sort { $0.x != $1.x ? $0.x < $1.x : ($0.seg != nil && $1.seg == nil) }
        var out: [Ch] = [], stops: [CGFloat] = []
        var cursor = L
        let template = v.chars.first { !$0.blank } ?? v.chars.first!
        var pending: Ch? = nil
        for pt in points {
            if let k = pt.seg, let j = joiners[k] { pending = j }
            if pt.x > cursor + 1.5 {
                let t = pending ?? template.copy()
                pending = nil
                t.t = "\t"; t.synthetic = true; t.st = false; t.stc = nil; t.rev = nil
                t.ul = underlined(cursor, pt.x); t.ulc = nil
                out.append(t)
                stops.append(((pt.x - L) * 10).rounded() / 10)
                cursor = pt.x
            }
            if let k = pt.seg {
                if let j = pending { j.t = " "; j.st = false; j.ul = false; j.rev = nil; out.append(j); pending = nil }
                out.append(contentsOf: segs[k].chars)
                cursor = max(cursor, segs[k].x1)
            }
        }
        if out.isEmpty { let t = v.chars[0]; t.t = "\t"; out = [t] }
        return (out, stops)
    }

    // MARK: 4. Balloons and reviewers

    struct Balloon {
        var page: Int
        var top: CGFloat               // mapped y of the label line top
        var initials: String
        var number: Int
        var replyTo: Int?              // the [XXnRm] reply label
        var label: String?
        var text: String
        var fill: Int?                 // box tint
        var stroke: Int?               // reviewer colour
        var isReply: Bool { replyTo != nil }
        var deletedBalloon = false
        var markup = false             // pane text that is not a Word balloon
    }

    struct Author { var color: Int; var name: String; var initials: String }

    static let labelRx = try! NSRegularExpression(pattern: "^\\S+ \\[(\\p{Lu}{1,5})(\\d+)(?:R(\\d+))?\\]:\\s*(.*)$")

    static func readBalloons(_ pages: [Page], _ sum: inout RedlineSummary) -> [Balloon] {
        var out: [Balloon] = []
        for p in pages where p.pane != nil {
            var cur: Int? = nil
            var curBox: Int? = nil
            var lastY: CGFloat = -1000
            var loose: [VLine] = []
            var fmtBox: Int? = nil
            func boxOf(_ v: VLine) -> Int? {
                let c = CGPoint(x: (v.x0 + v.x1) / 2, y: (v.chars[0].top + v.y) / 2)
                return p.boxes.indices.filter { p.boxes[$0].r.insetBy(dx: -1, dy: -1).contains(c) }.min { p.boxes[$0].r.height < p.boxes[$1].r.height }
            }
            func flushLoose() {
                guard !loose.isEmpty else { return }
                var t = ""
                for (i, l) in loose.enumerated() {
                    if i > 0 { t += l.y - loose[i - 1].y > 2.2 * l.size ? "\n" : " " }
                    t += l.text.trimmingCharacters(in: .whitespaces)
                }
                out.append(Balloon(page: p.index, top: loose[0].chars[0].top, initials: "", number: 0, replyTo: nil, label: nil, text: t, fill: nil, stroke: nil, markup: true))
                loose = []
            }
            for v in p.paneLines where !v.blank {
                let t = v.text.trimmingCharacters(in: .whitespaces)
                let ns = t as NSString
                let box = boxOf(v)
                if let m = labelRx.firstMatch(in: t, range: NSRange(location: 0, length: ns.length)) {
                    flushLoose()
                    let reply = m.range(at: 3).location != NSNotFound ? Int(ns.substring(with: m.range(at: 3))) : nil
                    out.append(Balloon(page: p.index, top: v.chars[0].top, initials: ns.substring(with: m.range(at: 1)),
                                       number: Int(ns.substring(with: m.range(at: 2))) ?? 0, replyTo: reply, label: ns.substring(to: m.range(at: 4).location),
                                       text: ns.substring(with: m.range(at: 4)), fill: box.flatMap { p.boxes[$0].fill }, stroke: box.flatMap { p.boxes[$0].stroke }))
                    cur = out.count - 1; curBox = box; lastY = v.y
                    continue
                }
                let sameBalloon: Bool = {
                    guard let k = cur else { return false }
                    if let b = curBox { return box == b }
                    return v.y - lastY < 2.2 * v.size
                }()
                if sameBalloon, let k = cur {
                    out[k].text += (out[k].text.hasSuffix(" ") || out[k].text.isEmpty ? "" : " ") + t
                    lastY = v.y
                } else if p.kind != .text {
                    cur = nil                  // a picture page: pane text is part of the picture
                } else if let b = box, let st = p.boxes[b].stroke, let fl = p.boxes[b].fill, chroma(st) > 0.25, hueClose(st, fl), chroma(fl) > 0.02 {
                    // A Word balloon without a comment label: "Formatted: …" (ignored) or "Deleted: …".
                    cur = nil
                    if fmtBox != b {
                        fmtBox = b
                        flushLoose()
                        sum.formattingBalloons += 1
                        if t.lowercased().hasPrefix("deleted:") {
                            out.append(Balloon(page: p.index, top: v.chars[0].top, initials: "", number: 0, replyTo: nil, label: nil, text: t, fill: nil, stroke: nil, deletedBalloon: true))
                        }
                    }
                } else {
                    cur = nil
                    if let l = loose.last, v.y - l.y > 2.2 * v.size, box == nil || boxOf(l) != box { flushLoose() }
                    loose.append(v)
                }
            }
            flushLoose()
        }
        return out
    }

    static func rgb(_ c: Int) -> (CGFloat, CGFloat, CGFloat) { (CGFloat((c >> 16) & 255) / 255, CGFloat((c >> 8) & 255) / 255, CGFloat(c & 255) / 255) }
    static func chroma(_ c: Int) -> CGFloat { let (r, g, b) = rgb(c); return max(r, g, b) - min(r, g, b) }
    static func hue(_ c: Int) -> CGFloat {
        let (r, g, b) = rgb(c); let mx = max(r, g, b), mn = min(r, g, b), d = mx - mn
        guard d > 0 else { return 0 }
        var h: CGFloat
        if mx == r { h = (g - b) / d } else if mx == g { h = (b - r) / d + 2 } else { h = (r - g) / d + 4 }
        h *= 60; if h < 0 { h += 360 }
        return h
    }
    static func hueClose(_ a: Int, _ b: Int, _ tol: CGFloat = 14) -> Bool { let d = abs(hue(a) - hue(b)); return min(d, 360 - d) <= tol }
    static func near(_ a: Int, _ b: Int, _ tol: Int = 8) -> Bool {
        abs(((a >> 16) & 255) - ((b >> 16) & 255)) <= tol && abs(((a >> 8) & 255) - ((b >> 8) & 255)) <= tol && abs((a & 255) - (b & 255)) <= tol
    }

    /// A reviewer colour is a chromatic text colour whose characters mostly carry a strike or
    /// underline rule OF THE SAME colour, and some of it struck through. Colour alone never
    /// makes a revision. Underlined text alone does only once a comment label ("Commented
    /// [AB1]:") has proven the file is a review printout, and never in a hyperlink colour: a
    /// reviewer who only inserts text strikes nothing.
    static func discoverAuthors(_ pages: [Page], _ balloons: [Balloon]) -> [Author] {
        var total: [Int: Int] = [:], ruled: [Int: Int] = [:], struck: [Int: Int] = [:], under: [Int: Int] = [:]
        for p in pages {
            for v in p.lines {
                for c in v.chars where !c.blank && !c.synthetic && chroma(c.color) > 0.25 {
                total[c.color, default: 0] += 1
                if (c.st && c.stc.map { near($0, c.color) } == true) || (c.ul && c.ulc.map { near($0, c.color) } == true) { ruled[c.color, default: 0] += 1 }
                if c.st && c.stc.map({ near($0, c.color) }) == true { struck[c.color, default: 0] += 1 }
                if c.ul && c.ulc.map({ near($0, c.color) }) == true { under[c.color, default: 0] += 1 }
            } }
        }
        let links: Set<Int> = [0x0563C1, 0x0000FF, 0x954F72]
        // Hyperlink and followed-hyperlink colours of Office themes (2007 to 2023+), browsers and
        // Google Docs. Underlined text in one of these is a link, never an insert-only reviewer.
        let linkLike: Set<Int> = links.union([0x467886, 0x96607D, 0x800080, 0x0000EE, 0x551A8B, 0x1155CC])
        let labelled = balloons.contains { $0.label != nil }
        var colors = total.keys.filter { k in
            let r = ruled[k] ?? 0
            guard r >= 3, Double(r) / Double(total[k]!) >= 0.6 else { return false }
            if links.contains(where: { near($0, k, 6) }) && (struck[k] ?? 0) == 0 { return false }
            // An underlined colour alone could be links (any link colour, not only Word's), and a
            // margin rule next to it could be a page border: struck text proves a reviewer.
            if (struck[k] ?? 0) > 0 { return true }
            // Insert-only reviewer: only after a comment label confirmed the printout.
            return labelled && (under[k] ?? 0) >= 3 && !linkLike.contains(where: { near($0, k, 6) })
        }
        // First appearance order keeps "Reviewer 1, 2" stable.
        var order: [Int] = []
        for p in pages { for v in p.lines { for c in v.chars where colors.contains(c.color) && !order.contains(c.color) { order.append(c.color) } } }
        colors = order
        var out: [Author] = []
        var unnamed = 0
        for c in colors {
            // Initials come from balloons drawn in this colour (box stroke), else from tint hue.
            var votes: [String: Int] = [:]
            for b in balloons where b.label != nil {
                if let s = b.stroke, near(s, c, 10) { votes[b.initials, default: 0] += 2 }
                else if b.stroke == nil, let f = b.fill, hueClose(f, c) { votes[b.initials, default: 0] += 1 }
            }
            if let best = votes.max(by: { $0.value < $1.value })?.key, !out.contains(where: { $0.initials == best }) {
                out.append(Author(color: c, name: best, initials: best))
            } else {
                unnamed += 1
                out.append(Author(color: c, name: "Reviewer \(unnamed)", initials: "R\(unnamed)"))
            }
        }
        return out
    }

    static func markRevisions(_ p: Page, _ authors: [Author]) {
        func author(_ c: Int?) -> Author? { c.flatMap { col in authors.first { near($0.color, col, 3) } } }
        for v in p.lines {
            for ch in v.chars where !(ch.synthetic && ch.t == "\t") {
                var a = author(ch.color)
                if a == nil && ch.blank { a = author(ch.ulc) }
                if let a { ch.rev = ch.st ? .del(a.name) : .ins(a.name) }
            }
            // A space in a reviewer's colour with no mark of its own (Word breaks the strike
            // between words) takes the revision of the words around it.
            let cs = v.chars
            for (i, ch) in cs.enumerated() where ch.blank && ch.rev != nil && !ch.st && !ch.ul {
                let prev = cs[..<i].last { !$0.blank }?.rev, next = cs[(i + 1)...].first { !$0.blank }?.rev
                if let p = prev, p == next { ch.rev = p }
                else if case .del(let a)? = prev, next == nil, case .ins(let b) = ch.rev!, a == b { ch.rev = prev }
                else if case .del(let a)? = next, prev == nil, case .ins(let b) = ch.rev!, a == b { ch.rev = next }
            }
        }
    }

    // MARK: 5. Footer, sections, paragraphs

    struct FooterInfo { var byPage: [Int: RedlineFooter] = [:] }

    static func detectFooters(_ pages: [Page]) -> FooterInfo {
        var info = FooterInfo()
        let tp = pages.filter { $0.kind == .text }
        var byKey: [String: [(Page, VLine)]] = [:]
        for p in tp {
            for v in p.lines where !v.blank && v.y > p.H * 0.88 {
                let key = v.text.replacingOccurrences(of: "[0-9]+", with: "#", options: .regularExpression).trimmingCharacters(in: .whitespaces)
                byKey[key, default: []].append((p, v))
            }
        }
        let need = min(3, max(2, tp.count))
        for (_, hits) in byKey where Set(hits.map { $0.0.index }).count >= need {
            for (p, v) in hits { p.footerLines.append(v) }
            // A page number: the first number moves with the page index by a constant.
            let nums = hits.compactMap { (p, v) -> (Int, [Int])? in
                let ns = v.text.components(separatedBy: CharacterSet.decimalDigits.inverted).compactMap { Int($0) }
                return ns.isEmpty ? nil : (p.index, ns)
            }
            let offsets = Set(nums.map { $0.1[0] - $0.0 })
            let c0 = hits[0].1.chars.first { !$0.blank }!
            var f = RedlineFooter(empty: false, font: family(c0.font), size: c0.z)
            let text = hits[0].1.text.trimmingCharacters(in: .whitespaces)
            if offsets.count == 1, nums.count >= 2 {
                // prefix PAGE middle TOTAL suffix
                let rx = try! NSRegularExpression(pattern: "^(\\D*)(\\d+)(?:(\\D+)(\\d+))?(\\D*)$")
                let ns = text as NSString
                if let m = rx.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) {
                    func g(_ i: Int) -> String? { m.range(at: i).location == NSNotFound ? nil : ns.substring(with: m.range(at: i)) }
                    f.prefix = g(1) ?? ""
                    if let mid = g(3), let tot = g(4) {
                        let totals = Set(nums.compactMap { $0.1.count > 1 ? $0.1[1] : nil })
                        if totals.count == 1, totals.first == pages.count { f.middle = mid; f.suffix = g(5) ?? "" }
                        else { f.suffix = mid + tot + (g(5) ?? "") }
                    } else { f.suffix = g(5) ?? "" }
                } else { f.staticText = text }
            } else {
                f.staticText = text
            }
            for (p, _) in hits { info.byPage[p.index] = f }
        }
        return info
    }

    final class Section {
        var kind: Kind
        var pages: [Page] = []
        var L: CGFloat = 72, R: CGFloat = 72
        var model = RedlineSection()
        init(_ k: Kind) { kind = k }
    }

    /// Maximal runs of consecutive pages of the same class and the same printed geometry.
    static func makeSections(_ pages: [Page]) -> [Section] {
        var out: [Section] = []
        for p in pages {
            let k: Kind = p.kind == .text ? .text : .picture
            if k == .text, let last = out.last, last.kind == .text, last.pages.last!.group == p.group { last.pages.append(p); continue }
            let s = Section(k); s.pages = [p]; out.append(s)
        }
        for s in out where s.kind == .text {
            let ls = s.pages.flatMap { $0.lines.filter { !$0.blank } }
            s.L = max(18, ls.map { $0.x0 }.min() ?? 72)
            s.R = max(18, s.pages[0].W - (ls.map { $0.x1 }.max() ?? 540) - 1)
        }
        return out
    }

    static func firstWordWidth(_ v: VLine) -> CGFloat {
        let cs = v.chars; var i = 0
        while i < cs.count && cs[i].blank { i += 1 }
        var j = i
        while j < cs.count && !cs[j].blank { j += 1 }
        return j > i ? cs[j - 1].x1 - cs[i].x0 : 0
    }

    /// build.py paragraphs(): join a line to the previous one only if it starts at the same
    /// left edge, the gap is under 1.3 line pitches, and its first word would NOT have fit.
    static func paragraphs(_ p: Page, right: CGFloat) -> [Para] {
        var paras: [Para] = []
        for v in p.lines {
            var cont = false
            if let pa = paras.last, !v.blank, !pa.lines.last!.blank, v.labelX == nil {
                let last = pa.lines.last!
                let gap = v.y - last.y
                let leftx: CGFloat? = (pa.lines.count > 1 || pa.hang) ? pa.left : nil
                let sameLeft = leftx.map { abs(v.x0 - $0) < 2 } ?? (v.x0 <= last.x0 + 30 && v.x0 >= last.x0 - 40)
                let wouldFit = last.x1 + 3.2 + firstWordWidth(v) < right - 1
                cont = gap < last.pitch * 1.3 && sameLeft && !wouldFit && last.segs.count == 1
            }
            if cont, let pa = paras.last {
                pa.lines.append(v)
                if pa.lines.count == 2 && !pa.hang { pa.left = v.x0 }
            } else {
                let pa = Para(); pa.lines = [v]; pa.hang = v.labelX != nil; pa.left = v.labelX ?? v.x0
                paras.append(pa)
            }
        }
        return paras
    }

    // MARK: 6. Comments

    static func assignComments(_ pages: [Page], _ balloons: [Balloon], _ authors: [Author],
                               _ comments: inout [RedlineComment], _ markers: inout [ObjectIdentifier: [(Bool, Int)]],
                               _ pictureMarkers: inout [Int: [Int]], _ sum: inout RedlineSummary) {
        // Comment tints: the fills of labelled balloon boxes, plus pale colours in a reviewer's hue.
        let tints = Set(balloons.compactMap { $0.label != nil ? $0.fill : nil })
        func isTint(_ c: Int) -> Bool {
            if tints.contains(where: { near($0, c, 4) }) { return true }
            let (r, g, b) = rgb(c)
            return min(r, g, b) > 0.7 && chroma(c) > 0.05 && authors.contains { hueClose($0.color, c) }
        }
        // Clusters in reading order; a cluster breaks on unhighlighted text or a picture page.
        struct Cluster { var color: Int; var start: Ch; var end: Ch; var startPage: Int; var endPage: Int; var endTop: CGFloat }
        var clusters: [Cluster] = []
        var cur: Int? = nil
        var lastPage = -2
        for p in pages {
            guard p.kind == .text else { cur = nil; continue }
            if p.index != lastPage + 1 { cur = nil }
            lastPage = p.index
            for v in p.paras.flatMap({ $0.lines }) {
                for c in v.chars {
                    if let h = c.hl, isTint(h) {
                        if let k = cur, clusters[k].color == h { clusters[k].end = c; clusters[k].endPage = p.index; clusters[k].endTop = c.top }
                        else { clusters.append(Cluster(color: h, start: c, end: c, startPage: p.index, endPage: p.index, endTop: c.top)); cur = clusters.count - 1 }
                    } else if !c.blank && c.hl == nil { cur = nil }
                }
            }
        }
        // Character order, for widening ranges that sit wholly on deleted text.
        var order: [Ch] = []
        var paraOf: [ObjectIdentifier: Int] = [:]
        var pidx = 0
        for p in pages where p.kind == .text {
            for pa in p.paras {
                for v in pa.lines { for c in v.chars { paraOf[ObjectIdentifier(c)] = pidx; order.append(c) } }
                pidx += 1
            }
        }
        var pos: [ObjectIdentifier: Int] = [:]
        for (i, c) in order.enumerated() { pos[ObjectIdentifier(c)] = i }
        func widen(_ a: Ch, _ b: Ch) -> (Ch, Ch) {
            guard let i = pos[ObjectIdentifier(a)], let j = pos[ObjectIdentifier(b)], i <= j else { return (a, b) }
            let real = order[i...j].filter { !$0.blank }
            guard !real.isEmpty, real.allSatisfy({ if case .del = $0.rev { return true } else { return false } }) else { return (a, b) }
            let para = paraOf[ObjectIdentifier(b)]
            var k = j + 1
            while k < order.count, paraOf[ObjectIdentifier(order[k])] == para {
                if !order[k].blank, order[k].rev.map({ if case .del = $0 { return false } else { return true } }) ?? true { return (a, order[k]) }
                k += 1
            }
            k = i - 1
            while k >= 0, paraOf[ObjectIdentifier(order[k])] == paraOf[ObjectIdentifier(a)] {
                if !order[k].blank, order[k].rev.map({ if case .del = $0 { return false } else { return true } }) ?? true { return (order[k], b) }
                k -= 1
            }
            return (a, b)
        }

        var anchorOf: [Int: (Ch, Ch)?] = [:]       // balloon index -> range (nil = picture page)
        let tops = balloons.indices.filter { balloons[$0].label != nil && !balloons[$0].isReply }
        for p in pages {
            let mine = tops.filter { balloons[$0].page == p.index }
            guard !mine.isEmpty else { continue }
            if p.kind != .text { for b in mine { anchorOf[b] = .some(nil) }; continue }
            let cl = clusters.filter { $0.endPage == p.index }
            var ok = cl.count == mine.count
            if ok {
                for (b, c) in zip(mine, cl) {
                    let bl = balloons[b]
                    let tintOK = bl.fill.map { near($0, c.color, 8) } ?? authors.contains { hueClose($0.color, c.color) }
                    if !tintOK || bl.top < c.endTop - 6 { ok = false }
                }
            }
            if ok {
                for (b, c) in zip(mine, cl) { anchorOf[b] = .some(widen(c.start, c.end)) }
            } else {
                // Approximate: the body line nearest the balloon, at or above it.
                for b in mine {
                    let top = balloons[b].top
                    let ls = p.lines.filter { !$0.blank }
                    guard let v = ls.last(where: { $0.chars[0].top <= top + 2 }) ?? ls.first else { anchorOf[b] = .some(nil); continue }
                    let ink = v.chars.filter { !$0.blank }
                    anchorOf[b] = .some((ink.first!, ink.last!))
                    sum.approximateComments += 1
                }
                sum.debug.append("page \(p.index + 1): \(mine.count) balloon(s), \(cl.count) highlight range(s): comments placed approximately")
            }
        }

        func add(_ author: String, _ initials: String, _ text: String, parent: Int?, range: (Ch, Ch)?, page: Int) -> Int {
            let id = comments.count
            comments.append(RedlineComment(id: id, author: author, initials: initials, text: text.trimmingCharacters(in: .whitespaces), parent: parent))
            if let (a, b) = range {
                markers[ObjectIdentifier(a), default: []].append((true, id))
                markers[ObjectIdentifier(b), default: []].append((false, id))
            } else { pictureMarkers[page, default: []].append(id) }
            return id
        }
        var idOf: [Int: Int] = [:]
        for b in tops {
            let bl = balloons[b]
            idOf[b] = add(bl.initials, bl.initials, bl.text, parent: nil, range: anchorOf[b] ?? nil, page: bl.page)
            sum.comments += 1
        }
        for (k, bl) in balloons.enumerated() where bl.label != nil && bl.isReply {
            // [XXnRm]: the parent is top-level comment n (else m), else the nearest one above.
            let parent = tops.last(where: { $0 < k && balloons[$0].number == bl.number })
                ?? tops.last(where: { $0 < k && balloons[$0].number == bl.replyTo })
                ?? tops.last(where: { $0 < k })
            guard let pb = parent, let pid = idOf[pb] else { continue }
            _ = add(bl.initials, bl.initials, bl.text, parent: pid, range: anchorOf[pb] ?? nil, page: balloons[pb].page)
            sum.replies += 1
        }
        // Pane text that is not a Word balloon, and sticky notes: comments at the nearest line.
        func nearest(_ p: Page, _ y: CGFloat, _ x: CGFloat?) -> (Ch, Ch)? {
            guard p.kind == .text else { return nil }
            let ls = p.lines.filter { !$0.blank }
            guard let v = ls.min(by: { abs($0.y - y) < abs($1.y - y) }) else { return nil }
            let ink = v.chars.filter { !$0.blank }
            if let x, let c = ink.min(by: { abs(($0.x0 + $0.x1) / 2 - x) < abs(($1.x0 + $1.x1) / 2 - x) }), var i = v.chars.firstIndex(where: { $0 === c }) {
                var j = i                           // the whole word under the note
                while i > 0, !v.chars[i - 1].blank { i -= 1 }
                while j + 1 < v.chars.count, !v.chars[j + 1].blank { j += 1 }
                return (v.chars[i], v.chars[j])
            }
            return (ink.first!, ink.last!)
        }
        for bl in balloons where bl.markup {
            _ = add("Markup", "M", bl.text, parent: nil, range: nearest(pages[bl.page], bl.top, nil), page: bl.page)
            sum.markupNotes += 1; sum.comments += 1
        }
        for p in pages {
            for n in p.raw.notes {
                let a = n.author.isEmpty ? "Note" : n.author
                let ini = String(a.split(separator: " ").compactMap { $0.first }.prefix(3)).uppercased()
                var range: (Ch, Ch)? = nil
                if p.pane != nil {
                    let y = (n.rect.maxY - p.y0) / p.s, x = (n.rect.minX - p.x0) / p.s
                    range = nearest(p, y, x)
                }
                _ = add(a, ini.isEmpty ? "N" : ini, n.text, parent: nil, range: range, page: p.index)
                sum.notes += 1; sum.comments += 1
            }
        }
    }

    // MARK: 7. Model

    static func family(_ f: RLFont) -> String {
        // "Times New Roman,Bold", "Bold,TimesNewRoman" (both seen), "Arial-BoldMT": keep the family part.
        let styleWords: Set<String> = ["Bold", "Italic", "BoldItalic", "Regular", "Oblique", "BoldOblique", "Semibold", "Light", "Black"]
        var n = f.name.split(separator: ",").map(String.init).first { !styleWords.contains($0) } ?? f.name
        if let dash = n.firstIndex(of: "-") { n = String(n[..<dash]) }
        for suf in ["PSMT", "PS", "MT"] where n.hasSuffix(suf) && n.count > suf.count + 2 { n = String(n.dropLast(suf.count)); break }
        let known = ["Helvetica": "Arial", "Times": "Times New Roman", "TimesNewRoman": "Times New Roman", "Courier": "Courier New",
                     "MSGothic": "MS Gothic", "SegoeUI": "Segoe UI", "SegoeUISymbol": "Segoe UI Symbol", "ArialMT": "Arial"]
        if let k = known[n] { return k }
        guard !n.isEmpty else { return "Times New Roman" }
        // CamelCase to words: "BookAntiqua" -> "Book Antiqua", "MSMincho" -> "MS Mincho".
        var out = ""
        let cs = Array(n)
        for (i, c) in cs.enumerated() {
            if i > 0, c.isUppercase, (cs[i - 1].isLowercase || (i + 1 < cs.count && cs[i + 1].isLowercase && cs[i - 1].isUppercase)) { out.append(" ") }
            out.append(c)
        }
        return out
    }

    static func pitchFactor(_ fam: String) -> CGFloat {
        ["Times New Roman": 1.149, "Arial": 1.149, "MS Gothic": 1.0, "Cambria": 1.172, "Calibri": 1.221, "Segoe UI": 1.33][fam] ?? 1.17
    }

    static func hex(_ c: Int) -> String { String(format: "%06X", c) }

    static func build(_ doc: PDFDocument, _ pages: [Page], _ sections: inout [Section], _ footer: FooterInfo,
                      _ comments: [RedlineComment], _ markers: [ObjectIdentifier: [(Bool, Int)]], _ pictureMarkers: [Int: [Int]],
                      _ m: inout RedlineDocModel, _ sum: inout RedlineSummary, _ options: Options) throws {
        m.comments = comments
        var fonts: [String: Int] = [:]
        for p in pages where p.kind == .text { for v in p.lines { for c in v.chars where !c.blank { fonts[family(c.font), default: 0] += 1 } } }
        m.baseFont = fonts.max { $0.value < $1.value }?.key ?? "Times New Roman"
        m.headers = [RedlineHeader()]           // 0 = empty
        m.footers = [RedlineFooter()]           // 0 = empty
        var revSpans: [String] = []

        func style(_ c: Ch) -> RedlineRunStyle {
            var s = RedlineRunStyle(font: family(c.font), bold: c.font.bold, italic: c.font.italic, size: c.z)
            if c.rev == nil {
                s.underline = c.ul
                if c.st {
                    s.strike = true
                    if let sc = c.stc, chroma(sc) > 0.25 { s.color = hex(sc) }
                }
                if s.color == nil && c.color != 0 && !c.blank { s.color = hex(c.color) }
            }
            return s
        }

        for (si, sec) in sections.enumerated() {
            let W = sec.pages[0].W, H = sec.pages[0].H
            var ms = RedlineSection(pageWidth: W, pageHeight: H)
            if sec.kind == .picture {
                let p = sec.pages[0]
                guard let jpg = renderPage(doc, p, dpi: 200) else { throw RedlineError("page \(p.index + 1) could not be drawn") }
                m.pictures.append((jpg, CGSize(width: W, height: H)))
                ms.left = 36; ms.right = 36; ms.top = 36; ms.bottom = 36; ms.headerDistance = 18; ms.footerDistance = 18
                var para = RedlineParagraph()
                for id in pictureMarkers[p.index] ?? [] { para.items.append(.commentStart(id)) }
                para.items.append(.picture(m.pictures.count - 1))
                for id in pictureMarkers[p.index] ?? [] { para.items.append(.commentEnd(id)) }
                para.markSize = 1
                if si == sections.count - 1 { m.finalSection = ms } else { para.section = ms }
                m.paragraphs.append(para)
                continue
            }
            // Header picture: an image in the top band, the same on every page of the section.
            let L = sec.L, R = sec.R
            var logo: CGRect? = nil
            let first = sec.pages[0]
            for im in first.images where im.maxY < H * 0.22 && im.width > 20 && im.height > 8 {
                let everywhere = sec.pages.allSatisfy { p in p.images.contains { abs($0.minX - im.minX) < 2 && abs($0.minY - im.minY) < 2 && abs($0.width - im.width) < 2 } }
                if everywhere && (logo == nil || im.width * im.height > logo!.width * logo!.height) { logo = im }
            }
            if let lg = logo, let png = renderCrop(doc, first, lg) {
                m.headers.append(RedlineHeader(image: png, imageExt: "png", size: lg.size, offsetX: lg.minX - L))
                ms.header = m.headers.count - 1
                ms.headerDistance = max(6, lg.minY)
            }
            let pageFooter = sec.pages.compactMap { footer.byPage[$0.index] }.first
            var footDist: CGFloat = 18
            if let f = pageFooter {
                let ys = sec.pages.flatMap { $0.footerLines.map { $0.y } }
                let yF = ys.sorted()[ys.count / 2]
                footDist = max(6, H - yF - 0.3 * f.size)
                if let k = m.footers.firstIndex(where: { !$0.empty && $0.font == f.font && $0.size == f.size && $0.prefix == f.prefix && $0.middle == f.middle && $0.suffix == f.suffix && $0.staticText == f.staticText }) {
                    ms.footer = k
                } else { m.footers.append(f); ms.footer = m.footers.count - 1 }
                ms.footerDistance = footDist
            }
            // Top margin under the header; bottom margin above the lowest body line.
            let firsts = sec.pages.compactMap { $0.paras.first?.lines.first }
            let topText = firsts.map { $0.y - $0.pitch + 0.216 * $0.size }.min() ?? 72
            var top = max(18, topText - 1)
            if let lg = logo { top = max(top, lg.maxY + 2) }
            let lasts = sec.pages.compactMap { $0.paras.last?.lines.last }
            let lowest = lasts.map { $0.y + 0.3 * $0.size }.max() ?? (H - 72)
            let bottom = max(12, min(36, H - lowest - 4))
            ms.left = L; ms.right = R; ms.top = top; ms.bottom = bottom
            let centre = (L + W - R) / 2

            for (pi, p) in sec.pages.enumerated() {
                var prevBase: CGFloat? = nil
                for (k, pa) in p.paras.enumerated() {
                    let lines = pa.lines
                    let v0 = lines[0]
                    let firstOnPage = k == 0
                    let brk = options.matchPages && firstOnPage && pi > 0
                    var para = RedlineParagraph()
                    // Indents.
                    let left = pa.left
                    let firstX = pa.hang ? v0.segs[0].chars[0].x0 : v0.x0
                    para.leftIndent = left - L
                    para.firstLine = firstX - left
                    // Tab stops: tabs and wide blanks.
                    var stops: [CGFloat] = []
                    for v in lines where !p.form {
                        for c in v.chars where c.t == "\t" || (c.blank && c.x1 - c.x0 > 5) {
                            c.t = "\t"
                            if abs(c.x1 - left) > 1.2 { stops.append(((c.x1 - L) * 10).rounded() / 10) }
                        }
                    }
                    para.tabStops = stops
                    // A centred single line.
                    let cx = (v0.x0 + v0.x1) / 2
                    if !p.form && lines.count == 1 && !pa.hang && v0.x0 - L > 40 && (abs(cx - W / 2) < 4 || abs(cx - centre) < 4) && v0.segs.count == 1 {
                        para.center = true; para.leftIndent = 0; para.firstLine = 0
                    }
                    // Exact line pitch and the space above, from the baselines.
                    let pitch = lines.count > 1 ? (lines.last!.y - lines[0].y) / CGFloat(lines.count - 1) : v0.pitch
                    let desc = 0.216 * v0.size
                    var before: CGFloat
                    if firstOnPage { before = max(0, v0.y - top - (pitch - desc)) }
                    else { before = max(0, v0.y - (prevBase ?? v0.y) - pitch) }
                    if options.matchPages {
                        para.lineExact = pitch
                        para.spaceBefore = before
                    } else {
                        para.spaceBefore = firstOnPage ? 0 : min(before, 18)
                    }
                    // Characters with line joins (a space unless the line ends in a hyphen / slash).
                    var chars: [Ch] = []
                    for (li, v) in lines.enumerated() {
                        if li > 0, let prev = chars.last, !" -\u{2010}\u{2013}/".contains(prev.t) {
                            let j = prev.copy(); j.t = " "; j.synthetic = true; chars.append(j)
                        }
                        chars.append(contentsOf: v.chars)
                    }
                    if p.form {
                        // Labels and fill-in lines: text at tab stops, blank lines as underlined tabs.
                        let f = formLine(v0, L) { markers[ObjectIdentifier($0)] != nil }
                        chars = f.chars
                        para.tabStops = f.stops; para.leftIndent = 0; para.firstLine = 0
                    }
                    let c0 = chars[0]
                    para.mark = RedlineRunStyle(font: family(c0.font), bold: c0.font.bold, italic: c0.font.italic, size: c0.z)
                    para.items = runs(chars, markers, style, &revSpans)
                    // A paragraph wholly inserted or deleted by one reviewer: its mark too (Reject All leaves no debris).
                    let ink = chars.filter { !$0.blank }
                    if let r = ink.first?.rev, ink.allSatisfy({ $0.rev == r }) { para.markRevision = r }
                    if brk {
                        if before > 1 {
                            // Word drops space-before after a page break: an exact-height spacer carries it.
                            var sp = RedlineParagraph()
                            sp.pageBreakBefore = true; sp.lineExact = before; sp.markSize = 1
                            m.paragraphs.append(sp)
                            para.spaceBefore = 0
                        } else { para.pageBreakBefore = true }
                    }
                    m.paragraphs.append(para)
                    prevBase = lines.last!.y
                }
                if !options.matchPages, pi > 0, p.paras.isEmpty { continue }
            }
            if si == sections.count - 1 { m.finalSection = ms }
            else if m.paragraphs.isEmpty == false {
                m.paragraphs[m.paragraphs.count - 1].section = ms
                m.paragraphs[m.paragraphs.count - 1].markRevision = nil
            }
            sec.model = ms
        }
        // Tracked changes as Word counts them: contiguous spans of one kind by one reviewer.
        var prev = "-"
        for r in revSpans { if r != prev { if r.hasPrefix("i:") { sum.insertions += 1 } else if r.hasPrefix("d:") { sum.deletions += 1 } }; prev = r }
        // Size guard: pictures over ~40 MB are drawn again at a lower resolution.
        let picBytes = m.pictures.reduce(0) { $0 + $1.data.count }
        if picBytes > 40_000_000 {
            var k = 0
            for p in pages where p.kind != .text {
                if k < m.pictures.count, let j = renderPage(doc, p, dpi: 120) { m.pictures[k].data = j }
                k += 1
            }
        }
    }

    /// emit_runs(): one run per stretch of equal formatting and revision; comment marks split runs.
    static func runs(_ chars: [Ch], _ markers: [ObjectIdentifier: [(Bool, Int)]], _ style: (Ch) -> RedlineRunStyle,
                     _ revSpans: inout [String]) -> [RedlineInline] {
        var out: [RedlineInline] = []
        var i = 0
        let n = chars.count
        while i < n {
            let c = chars[i]
            for (isStart, id) in markers[ObjectIdentifier(c)] ?? [] where isStart { out.append(.commentStart(id)) }
            let st = style(c), rev = c.rev
            var j = i, t = ""
            while j < n, style(chars[j]) == st, chars[j].rev == rev {
                if j > i, (markers[ObjectIdentifier(chars[j])] ?? []).contains(where: { $0.0 }) { break }
                t += chars[j].t
                if (markers[ObjectIdentifier(chars[j])] ?? []).contains(where: { !$0.0 }) { j += 1; break }
                j += 1
            }
            out.append(.text(t, st, rev))
            switch rev { case .ins(let a): revSpans.append("i:" + a); case .del(let a): revSpans.append("d:" + a); case nil: if !t.trimmingCharacters(in: .whitespaces).isEmpty { revSpans.append("-") } }
            for (isStart, id) in markers[ObjectIdentifier(chars[j - 1])] ?? [] where !isStart { out.append(.commentEnd(id)) }
            i = j
        }
        return out
    }

    // MARK: Pictures

    static func renderPage(_ doc: PDFDocument, _ p: Page, dpi: CGFloat) -> Data? {
        // The shrunk page only (not the balloon pane), scaled back up to full size.
        let crop = CGRect(x: p.x0, y: p.y0, width: p.W * p.s, height: p.H * p.s)
        return render(doc, p, crop, pixelsWide: pixels(p.W / 72 * dpi), jpeg: true)
    }

    static func renderCrop(_ doc: PDFDocument, _ p: Page, _ mapped: CGRect) -> Data? {
        let crop = CGRect(x: p.x0 + mapped.minX * p.s, y: p.y0 + mapped.minY * p.s, width: mapped.width * p.s, height: mapped.height * p.s)
        return render(doc, p, crop, pixelsWide: pixels(mapped.width / 72 * 300), jpeg: false)
    }

    /// A pixel count from page geometry: never traps (non-finite or huge values clamp).
    static func pixels(_ v: CGFloat) -> Int { v.isFinite ? Int(max(0, min(20_000, v))) : 0 }

    static func render(_ doc: PDFDocument, _ p: Page, _ crop: CGRect, pixelsWide: Int, jpeg: Bool) -> Data? {
        guard let page = doc.page(at: p.index), crop.width > 1, crop.height > 1,
              [crop.minX, crop.minY, crop.width, crop.height].allSatisfy({ $0.isFinite && abs($0) <= 100_000 }) else { return nil }
        let pw = max(8, min(6000, pixelsWide)), ph = max(8, min(12_000, pixels((CGFloat(pw) * crop.height / crop.width).rounded())))
        guard let ctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(.white); ctx.fill(CGRect(x: 0, y: 0, width: pw, height: ph))
        let k = CGFloat(pw) / crop.width
        let mb = page.bounds(for: .mediaBox)
        ctx.scaleBy(x: k, y: k)
        // crop is top-left in sheet points; PDF space is bottom-left.
        ctx.translateBy(x: -(crop.minX + mb.minX), y: -(mb.maxY - crop.maxY))
        ctx.interpolationQuality = .high
        page.draw(with: .mediaBox, to: ctx)
        guard let img = ctx.makeImage() else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, (jpeg ? "public.jpeg" : "public.png") as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, img, jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary : nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}

// MARK: - Structural validator (before anything is kept)

enum RedlineValidator {

    final class Collector: NSObject, XMLParserDelegate {
        var counts: [String: Int] = [:]          // "elem:id" occurrences
        var ids: [String: [String]] = [:]        // attribute name -> values
        var words = ""
        var inText = false
        func parser(_ parser: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName q: String?, attributes a: [String: String] = [:]) {
            switch e {
            case "w:commentRangeStart", "w:commentRangeEnd", "w:commentReference", "w:comment":
                counts["\(e):\(a["w:id"] ?? "?")", default: 0] += 1
            case "w:ins", "w:del": ids["rev", default: []].append(a["w:id"] ?? "?")
            case "wp:docPr": ids["docPr", default: []].append(a["id"] ?? "?")
            case "w15:commentEx":
                ids["paraEx", default: []].append(a["w15:paraId"] ?? "?")
                if let p = a["w15:paraIdParent"] { ids["parent", default: []].append(p) }
            case "w:p": if let p = a["w14:paraId"] { ids["paraId", default: []].append(p) }; words += " "
            case "w:t", "w:delText": inText = true
            case "w:tab": words += " "
            default: break
            }
            for (k, v) in a where k == "r:id" || k == "r:embed" { ids["rel", default: []].append(v) }
        }
        func parser(_ parser: XMLParser, didEndElement e: String, namespaceURI: String?, qualifiedName q: String?) {
            if e == "w:t" || e == "w:delText" { inText = false }
        }
        func parser(_ parser: XMLParser, foundCharacters s: String) { if inText { words += s } }
    }

    static func parse(_ d: Data) -> Collector? {
        let c = Collector()
        let p = XMLParser(data: d)
        p.delegate = c
        return p.parse() ? c : nil
    }

    static func documentWords(_ parts: [(String, Data)]) -> [String] {
        guard let d = parts.first(where: { $0.0 == "word/document.xml" })?.1, let c = parse(d) else { return [] }
        return RedlineValidator.tokens(c.words)
    }

    static func validate(_ parts: [(String, Data)]) throws {
        var byName: [String: Data] = [:]
        for (n, d) in parts { byName[n] = d }
        var col: [String: Collector] = [:]
        for (n, d) in parts where n.hasSuffix(".xml") || n.hasSuffix(".rels") {
            guard let c = parse(d) else { throw RedlineError("\(n) is not well-formed XML") }
            col[n] = c
        }
        guard let doc = col["word/document.xml"] else { throw RedlineError("no document part") }
        // Comments: one start, one end, one reference, one comment and one commentEx per id.
        let cm = col["word/comments.xml"]
        var cids = Set<String>()
        for k in doc.counts.keys { cids.insert(String(k.split(separator: ":").last!)) }
        if let cm { for k in cm.counts.keys { cids.insert(String(k.split(separator: ":").last!)) } }
        for id in cids {
            for e in ["w:commentRangeStart", "w:commentRangeEnd", "w:commentReference"] where doc.counts["\(e):\(id)"] != 1 {
                throw RedlineError("comment \(id): \(e) appears \(doc.counts["\(e):\(id)"] ?? 0) times")
            }
            if cm?.counts["w:comment:\(id)"] != 1 { throw RedlineError("comment \(id) has no text part") }
        }
        if let ex = col["word/commentsExtended.xml"] {
            let paras = ex.ids["paraEx"] ?? []
            guard paras.count == cids.count, Set(paras).count == paras.count else { throw RedlineError("comment threads do not match the comments") }
            let all = Set(cm?.ids["paraId"] ?? [])
            for p in paras where !all.contains(p) { throw RedlineError("comment thread \(p) has no paragraph") }
            for p in ex.ids["parent"] ?? [] where !Set(paras).contains(p) { throw RedlineError("a reply's parent is missing") }
            for p in all { guard let v = UInt32(p, radix: 16), v < 0x80000000 else { throw RedlineError("bad paragraph id \(p)") } }
        }
        let revs = doc.ids["rev"] ?? []
        guard Set(revs).count == revs.count else { throw RedlineError("tracked change ids repeat") }
        var docPr = doc.ids["docPr"] ?? []
        for (n, c) in col where n.hasPrefix("word/header") || n.hasPrefix("word/footer") { docPr += c.ids["docPr"] ?? [] }
        guard Set(docPr).count == docPr.count else { throw RedlineError("drawing ids repeat") }
        // Relationships: every id used resolves; every target exists; every part has a type.
        let ct = String(decoding: byName["[Content_Types].xml"] ?? Data(), as: UTF8.self)
        for (n, c) in col where n.hasPrefix("word/") && n.hasSuffix(".xml") {
            let relsName = (n as NSString).deletingLastPathComponent + "/_rels/" + (n as NSString).lastPathComponent + ".rels"
            let used = Set(c.ids["rel"] ?? [])
            let relsXML = byName[relsName].map { String(decoding: $0, as: UTF8.self) } ?? ""
            for r in used where !relsXML.contains("Id=\"\(r)\"") { throw RedlineError("\(n) uses \(r) with no relationship") }
            if !ct.contains("PartName=\"/\(n)\"") { throw RedlineError("\(n) has no content type") }
        }
        var targets = Set<String>()
        for (n, d) in parts where n.hasSuffix(".rels") && n.hasPrefix("word/") {
            let s = String(decoding: d, as: UTF8.self)
            let rx = try! NSRegularExpression(pattern: "Target=\"([^\"]+)\"")
            for m in rx.matches(in: s, range: NSRange(location: 0, length: (s as NSString).length)) {
                let t = "word/" + (s as NSString).substring(with: m.range(at: 1))
                guard byName[t] != nil else { throw RedlineError("relationship target \(t) is missing") }
                targets.insert(t)
            }
        }
        for (n, _) in parts where n.hasPrefix("word/media/") && !targets.contains(n) { throw RedlineError("\(n) is not referenced") }
    }

    static func tokens(_ s: String) -> [String] {
        s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// Fraction of `a` found in `b` in the same order (greedy, windowed).
    static func inOrderRatio(_ a: [String], _ b: [String]) -> Double {
        guard !a.isEmpty else { return 1 }
        var j = 0, hit = 0
        for t in a {
            var k = j
            let limit = min(b.count, j + 60)
            while k < limit && b[k] != t { k += 1 }
            if k < limit { hit += 1; j = k + 1 }
        }
        return Double(hit) / Double(a.count)
    }

    /// Runs on the caller's (background) thread: the OOXML importer does not use WebKit, so it
    /// needs no main thread, and up to ~40 MB of page pictures would stall the UI there.
    static func opens(_ url: URL) -> Bool {
        (try? NSAttributedString(url: url, options: [.documentType: NSAttributedString.DocumentType.officeOpenXML], documentAttributes: nil)) != nil
    }
}
