// RedlineScanner — reads a PDF page's content stream with CGPDFScanner and returns every
// visible glyph (Unicode, fill colour, size, box, baseline) and every painted path (box,
// fill / stroke colour, dash). Used by the Word review-printout rebuild (RedlineRebuildEngine).
//
// Why not PDFKit: PDFKit's characterBounds puts boxes on the wrong characters on lines with
// tracked changes and exposes no vector paths, and both are what this feature reads
// (strike and underline marks, comment highlights, the balloon pane).
//
// Coordinates out of this file: PDF points of the page's media box, TOP-LEFT origin.
// Hardened for hostile input (this runs on EVERY PDF that reaches Save as Word, through the
// detector, so a Swift trap here would crash Jack on ordinary files):
// - no PDF number becomes an Int without a range check (safeInt), no unchecked arithmetic;
// - Form recursion has a depth cap and a cycle check; named colour spaces have a depth cap;
// - Q on an empty stack is ignored; non-finite or huge matrices are refused;
// - glyphs with a size outside (0, 2000] pt or a coordinate past 1e5 pt are dropped, and
//   paths / images with such coordinates too; page boxes past 14,400 pt throw;
// - a work budget (RLContext) bounds operators per page, Form invocations per page, CMap and
//   width codes per document, and wall-clock time, and honours cancellation. Over budget, the
//   scan throws RedlineError (callers fall back to the ordinary path). Glyph / path counts are capped.
import Foundation
import CoreGraphics

final class RLFont {
    var name = ""                 // BaseFont, subset prefix stripped
    var twoByte = false
    var toUni: [UInt32: String] = [:]
    var widths: [UInt32: CGFloat] = [:]   // glyph space / 1000
    var defaultWidth: CGFloat = 0
    var asc: CGFloat = 0.8
    var desc: CGFloat = -0.2
    var bold = false
    var italic = false
}

struct RLGlyph {
    var t: String
    var x0, y0, x1, y1: CGFloat      // box, top-left origin
    var ox, oy: CGFloat              // origin (baseline point)
    var size: CGFloat
    var color: Int                   // 0xRRGGBB
    var font: RLFont
}

struct RLPaint {
    var x0, y0, x1, y1: CGFloat
    var fill: Bool, stroke: Bool
    var fc: Int, sc: Int
    var dash: Bool
}

struct RLNote {                      // a sticky-note style annotation with text
    var rect: CGRect                 // top-left origin
    var author: String
    var text: String
}

struct RLRawPage {
    var width: CGFloat = 612, height: CGFloat = 792
    var glyphs: [RLGlyph] = []
    var paints: [RLPaint] = []
    var images: [CGRect] = []
    var notes: [RLNote] = []
    var clips = 0
    var dropped = 0                  // glyphs left out for an impossible size or position
}

/// One document's scan budget and font cache, shared by every page scanned with it.
/// Not thread-safe: one context per scanning thread.
final class RLContext {
    static let maxOpsPerPage = 2_000_000       // operators + shown string bytes + TJ elements
    static let maxFormsPerPage = 20_000        // Form XObject invocations (fan-out, not just depth)
    static let maxCodes = 2_000_000            // ToUnicode + width entries, whole document
    let deadline: Date
    let cancelled: (() -> Bool)?
    var codes = 0
    var fontCache: [Int: RLFont] = [:]         // font dictionaries live as long as the document
    var error: Error? = nil
    init(seconds: TimeInterval, cancelled: (() -> Bool)? = nil) {
        deadline = Date().addingTimeInterval(seconds); self.cancelled = cancelled
    }
    /// Charge `n` CMap / width codes; false (and an error) once the document is over budget.
    func charge(codes n: Int) -> Bool {
        if error != nil { return false }
        codes += max(0, n)
        if codes > RLContext.maxCodes { error = RedlineError("the fonts' character maps are too large to read") ; return false }
        return true
    }
    /// Deadline and cancellation (called every few thousand operators).
    func check() {
        guard error == nil else { return }
        if cancelled?() == true { error = CancellationError() }
        else if Date() > deadline { error = RedlineError("reading the pages took too long") }
    }
}

enum RedlineScanner {

    static let maxGlyphs = 400_000
    static let maxPaints = 200_000
    static let maxDepth = 8
    static let maxCoord: CGFloat = 100_000        // pt; anything further is not on a page
    static let maxPage: CGFloat = 14_400          // pt; the PDF limit (200 in) without UserUnit

    /// A PDF number as an Int, or nil unless it is finite and in [lo, hi]. Every PDF number
    /// that becomes an Int goes through this: Int(x) traps on out-of-range values.
    static func safeInt(_ v: CGFloat?, _ lo: CGFloat = -2_147_483_648, _ hi: CGFloat = 4_294_967_295) -> Int? {
        guard let v, v.isFinite, v >= lo, v <= hi else { return nil }
        return Int(v)
    }

    static func scan(_ page: CGPDFPage, _ ctx: RLContext) throws -> RLRawPage {
        if let e = ctx.error { throw e }
        let mb = page.getBoxRect(.mediaBox)
        guard [mb.minX, mb.minY, mb.maxX, mb.maxY].allSatisfy({ $0.isFinite && abs($0) <= maxCoord }),
              mb.width > 0, mb.height > 0, mb.width <= maxPage, mb.height <= maxPage else {
            throw RedlineError("a page size is out of range")
        }
        let sc = State()
        sc.ctx = ctx
        sc.out.width = mb.width; sc.out.height = mb.height
        sc.pageH = mb.maxY; sc.pageX = mb.minX
        sc.table = table
        let cs = CGPDFContentStreamCreateWithPage(page)
        run(sc, cs)
        CGPDFContentStreamRelease(cs)
        if let e = ctx.error { throw e }
        sc.out.notes = notes(page, sc)
        return sc.out
    }

    // MARK: - Fonts

    // Standard-14 Helvetica widths for ASCII 32...126 (AFM). Other base-14 faces without
    // /Widths borrow them (Courier is fixed 600); only the box widths matter here.
    static let helvW: [CGFloat] = [278,278,355,556,556,889,667,191,333,333,389,584,278,333,278,278,556,556,556,556,556,556,556,556,556,556,278,278,584,584,584,556,1015,667,667,722,722,667,611,778,722,278,500,667,556,833,722,778,667,778,722,667,611,722,667,944,667,667,611,278,278,278,469,556,333,556,556,500,556,556,278,556,556,222,222,500,222,833,556,556,556,556,333,500,278,556,500,722,500,500,500,334,260,334,584]
    static let base14 = ["Helvetica", "Arial", "Times", "Courier", "Symbol", "ZapfDingbats"]

    static func name(_ d: CGPDFDictionaryRef, _ k: String) -> String? {
        var p: UnsafePointer<CChar>?
        return CGPDFDictionaryGetName(d, k, &p) ? String(cString: p!) : nil
    }
    static func num(_ d: CGPDFDictionaryRef, _ k: String) -> CGFloat? {
        var r: CGPDFReal = 0
        return CGPDFDictionaryGetNumber(d, k, &r) ? r : nil
    }
    static func num(_ a: CGPDFArrayRef, _ i: Int) -> CGFloat? {
        var r: CGPDFReal = 0
        return CGPDFArrayGetNumber(a, i, &r) ? r : nil
    }
    static func string(_ d: CGPDFDictionaryRef, _ k: String) -> String? {
        var s: CGPDFStringRef?
        guard CGPDFDictionaryGetString(d, k, &s), let s, let cf = CGPDFStringCopyTextString(s) else { return nil }
        return cf as String
    }

    static func hexBytes(_ s: Substring) -> [UInt8] {
        var out: [UInt8] = []; var cur: UInt8 = 0; var half = false
        for c in s.utf8 {
            var v: UInt8
            switch c { case 48...57: v = c - 48; case 65...70: v = c - 55; case 97...102: v = c - 87; default: continue }
            if half { out.append(cur << 4 | v); half = false } else { cur = v; half = true }
        }
        if half { out.append(cur << 4) }
        return out
    }
    static func code(_ b: [UInt8]) -> UInt32 { b.prefix(4).reduce(0) { $0 << 8 | UInt32($1) } }
    static func utf16be(_ b: [UInt8]) -> String {
        var u: [UInt16] = []; var i = 0
        while i + 1 < b.count { u.append(UInt16(b[i]) << 8 | UInt16(b[i + 1])); i += 2 }
        return String(decoding: u, as: UTF16.self)
    }

    static func parseToUnicode(_ data: Data, into f: RLFont, _ ctx: RLContext) {
        guard data.count < 4_000_000, ctx.charge(codes: data.count / 64), let text = String(data: data, encoding: .isoLatin1) else { return }
        var toks: [Substring] = []
        var i = text.startIndex
        while i < text.endIndex {
            let c = text[i]
            if c == "<" {
                let j = text[i...].firstIndex(of: ">") ?? text.endIndex
                toks.append(text[i..<j]); i = j < text.endIndex ? text.index(after: j) : j; continue
            }
            if c == "[" || c == "]" { toks.append(text[i...i]); i = text.index(after: i); continue }
            if c.isWhitespace { i = text.index(after: i); continue }
            var j = i
            while j < text.endIndex, !text[j].isWhitespace, text[j] != "<", text[j] != "[", text[j] != "]" { j = text.index(after: j) }
            toks.append(text[i..<j]); i = j
        }
        func isHex(_ t: Substring) -> Bool { t.first == "<" }
        var k = 0
        while k < toks.count {
            if toks[k] == "begincodespacerange" {
                k += 1
                if k < toks.count, isHex(toks[k]) { f.twoByte = hexBytes(toks[k]).count == 2 || f.twoByte }
            } else if toks[k] == "beginbfchar" {
                k += 1
                while k + 1 < toks.count, toks[k] != "endbfchar" {
                    guard ctx.charge(codes: 1) else { return }
                    f.toUni[code(hexBytes(toks[k]))] = utf16be(hexBytes(toks[k + 1])); k += 2
                }
            } else if toks[k] == "beginbfrange" {
                k += 1
                while k + 2 < toks.count, toks[k] != "endbfrange" {
                    let lo = code(hexBytes(toks[k])), hi = code(hexBytes(toks[k + 1]))
                    if toks[k + 2] == "[" {
                        var m = k + 3; var c = lo
                        while m < toks.count, toks[m] != "]" { guard ctx.charge(codes: 1) else { return }; f.toUni[c] = utf16be(hexBytes(toks[m])); c &+= 1; m += 1 }
                        k = m + 1
                    } else {
                        var dst = hexBytes(toks[k + 2])
                        if hi >= lo && hi - lo < 65536 && !dst.isEmpty {
                            guard ctx.charge(codes: Int(hi - lo) + 1) else { return }
                            for c in lo...hi {
                                f.toUni[c] = utf16be(dst)
                                var p = dst.count - 1
                                while p >= 0 { if dst[p] == 255 { dst[p] = 0; p -= 1 } else { dst[p] += 1; break } }
                            }
                        }
                        k += 3
                    }
                }
            } else { k += 1 }
        }
    }

    static func loadFont(_ fd: CGPDFDictionaryRef, _ ctx: RLContext) -> RLFont {
        let f = RLFont()
        var base = name(fd, "BaseFont") ?? ""
        if base.count > 7, base.dropFirst(6).first == "+", base.prefix(6).allSatisfy({ $0.isUppercase }) { base = String(base.dropFirst(7)) }
        f.name = base
        let sub = name(fd, "Subtype") ?? ""
        var desc: CGPDFDictionaryRef? = nil
        if sub == "Type0" {
            f.twoByte = true
            var arr: CGPDFArrayRef?, d0: CGPDFDictionaryRef?
            if CGPDFDictionaryGetArray(fd, "DescendantFonts", &arr), let arr, CGPDFArrayGetDictionary(arr, 0, &d0), let d0 {
                f.defaultWidth = num(d0, "DW") ?? 1000
                var w: CGPDFArrayRef?
                if CGPDFDictionaryGetArray(d0, "W", &w), let w {
                    let n = CGPDFArrayGetCount(w); var i = 0
                    while i < n {
                        guard let c0 = num(w, i), c0 >= 0, c0 < 65536 else { break }
                        var sa: CGPDFArrayRef?
                        let u0 = UInt32(c0)                    // c0 is checked finite and in [0, 65536)
                        if CGPDFArrayGetArray(w, i + 1, &sa), let sa {
                            let cnt = min(CGPDFArrayGetCount(sa), 65536)
                            guard ctx.charge(codes: cnt) else { break }
                            for j in 0..<cnt { f.widths[u0 &+ UInt32(j)] = num(sa, j) ?? 0 }
                            i += 2
                        } else {
                            let c1 = num(w, i + 1) ?? c0, wv = num(w, i + 2) ?? 0
                            if c1.isFinite, c1 >= c0, c1 - c0 < 65536 {
                                let u1 = UInt32(c1)
                                guard ctx.charge(codes: Int(u1 - u0) + 1) else { break }
                                for c in u0...u1 { f.widths[c] = wv }
                            }
                            i += 3
                        }
                    }
                }
                var dd: CGPDFDictionaryRef?
                if CGPDFDictionaryGetDictionary(d0, "FontDescriptor", &dd) { desc = dd }
            }
        } else {
            let first = num(fd, "FirstChar") ?? 0
            var w: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(fd, "Widths", &w), let w, let u0 = safeInt(first, 0, 65535) {
                let cnt = min(CGPDFArrayGetCount(w), 65536)
                if ctx.charge(codes: cnt) { for j in 0..<cnt { f.widths[UInt32(u0) &+ UInt32(j)] = num(w, j) ?? 0 } }
            } else if base14.contains(where: { base.hasPrefix($0) }) {
                let k: CGFloat = base.hasPrefix("Times") ? 0.92 : 1
                for (j, v) in helvW.enumerated() { f.widths[UInt32(32 + j)] = base.hasPrefix("Courier") ? 600 : v * k }
                f.asc = 1.075; f.desc = -0.299      // MuPDF's base-14 (Nimbus) box: keeps the strike band where attrs expects it
            }
            var dd: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(fd, "FontDescriptor", &dd), let dd { desc = dd; f.defaultWidth = num(dd, "MissingWidth") ?? 0 }
        }
        if let d = desc {
            if let a = num(d, "Ascent"), let ds = num(d, "Descent"), a != 0 { f.asc = a / 1000; f.desc = ds / 1000 }
            if let v = safeInt(num(d, "Flags")) {
                if v & (1 << 18) != 0 { f.bold = true }
                if v & (1 << 6) != 0 { f.italic = true }
            }
            if let wt = num(d, "FontWeight"), wt >= 600 { f.bold = true }
        }
        let low = base.lowercased()
        if low.contains("bold") || low.contains("black") || low.contains("heavy") || low.contains("semibold") { f.bold = true }
        if low.contains("italic") || low.contains("oblique") { f.italic = true }
        // Glyph boxes are 1 em tall when the font says less (MuPDF's stext rule; the
        // strike / underline bands below are fractions of this height).
        if f.asc - f.desc < 1 && f.asc - f.desc > 0 { let h = f.asc - f.desc; f.asc /= h; f.desc /= h }
        var tu: CGPDFStreamRef?
        if CGPDFDictionaryGetStream(fd, "ToUnicode", &tu), let tu {
            var fmt = CGPDFDataFormat.raw
            if let data = CGPDFStreamCopyData(tu, &fmt) as Data? { parseToUnicode(data, into: f, ctx) }
            if sub == "Type0" { f.twoByte = true }
        }
        return f
    }

    // MARK: - State

    struct GState {
        var ctm = CGAffineTransform.identity
        var fill: [CGFloat] = [0]
        var stroke: [CGFloat] = [0]
        var fillN = 1, strokeN = 1
        var dash = false
        var font: RLFont? = nil
        var fontSize: CGFloat = 0
        var tc: CGFloat = 0, tw: CGFloat = 0, th: CGFloat = 1, tl: CGFloat = 0, ts: CGFloat = 0
        var invisible = false
    }

    final class State {
        var gs = GState()
        var stack: [GState] = []
        var tm = CGAffineTransform.identity, tlm = CGAffineTransform.identity
        var path: [CGPoint] = []
        var cur = CGPoint.zero, start = CGPoint.zero
        var out = RLRawPage()
        var csStack: [CGPDFContentStreamRef] = []
        var forms: [Int] = []          // Form streams being scanned (cycle check)
        var ctx: RLContext!
        var ops = 0, sinceCheck = 0, formCalls = 0
        var pageH: CGFloat = 792, pageX: CGFloat = 0
        var table: CGPDFOperatorTableRef!
    }

    static func st(_ info: UnsafeMutableRawPointer?) -> State { Unmanaged<State>.fromOpaque(info!).takeUnretainedValue() }
    static func popN(_ s: CGPDFScannerRef, _ n: Int) -> [CGFloat] {
        var out = [CGFloat](repeating: 0, count: n)
        for i in stride(from: n - 1, through: 0, by: -1) { var r: CGPDFReal = 0; if CGPDFScannerPopNumber(s, &r) { out[i] = r } }
        return out
    }
    static func finite(_ v: [CGFloat]) -> Bool { v.allSatisfy { $0.isFinite && abs($0) < 1e7 } }

    static func rgb(_ c: [CGFloat]) -> Int {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        switch c.count {
        case 1: r = c[0]; g = c[0]; b = c[0]
        case 3: r = c[0]; g = c[1]; b = c[2]
        case 4: r = (1 - c[0]) * (1 - c[3]); g = (1 - c[1]) * (1 - c[3]); b = (1 - c[2]) * (1 - c[3])
        default: return 0
        }
        func q(_ v: CGFloat) -> Int { Int((max(0, min(1, v.isFinite ? v : 0)) * 255).rounded()) }
        return q(r) << 16 | q(g) << 8 | q(b)
    }

    static func components(_ sc: State, _ nm: String, depth: Int = 0) -> Int {
        guard depth < 6 else { return 3 }          // named spaces that refer to each other
        switch nm {
        case "DeviceGray", "CalGray", "G": return 1
        case "DeviceRGB", "CalRGB", "RGB": return 3
        case "DeviceCMYK", "CMYK": return 4
        case "Pattern": return 0
        default:
            guard let cs = sc.csStack.last, let obj = CGPDFContentStreamGetResource(cs, "ColorSpace", nm) else { return 3 }
            var arr: CGPDFArrayRef?
            if CGPDFObjectGetValue(obj, .array, &arr), let arr {
                var p: UnsafePointer<CChar>?
                if CGPDFArrayGetName(arr, 0, &p) {
                    let n0 = String(cString: p!)
                    if n0 == "ICCBased" {
                        var s: CGPDFStreamRef?
                        if CGPDFArrayGetStream(arr, 1, &s), let s, let d = CGPDFStreamGetDictionary(s), let n = safeInt(num(d, "N"), 0, 8), [1, 3, 4].contains(n) { return n }
                        return 3
                    }
                    if n0 == "Separation" || n0 == "Indexed" || n0 == "DeviceN" || n0 == "Pattern" { return 0 }  // skipped: colour unknown
                    if n0 == nm { return 3 }
                    return components(sc, n0, depth: depth + 1)
                }
            }
            return 3
        }
    }

    static func map(_ sc: State, _ p: CGPoint) -> CGPoint {
        let q = p.applying(sc.gs.ctm); return CGPoint(x: q.x - sc.pageX, y: sc.pageH - q.y)
    }

    static func onPage(_ v: [CGFloat]) -> Bool { v.allSatisfy { $0.isFinite && abs($0) <= maxCoord } }
    /// A matrix is kept only if every entry is finite and moderate (nested `cm` cannot grow without bound).
    static func sane(_ m: CGAffineTransform) -> Bool { finite([m.a, m.b, m.c, m.d, m.tx, m.ty]) }

    /// Charge the work budget; false once the page or document is over it (the scanner is stopped).
    static func tick(_ scanner: CGPDFScannerRef, _ s: State, _ cost: Int = 1) -> Bool {
        if s.ctx.error == nil {
            s.ops += cost; s.sinceCheck += cost
            if s.ops > RLContext.maxOpsPerPage { s.ctx.error = RedlineError("a page has too many drawing operations") }
            else if s.sinceCheck >= 4096 { s.sinceCheck = 0; s.ctx.check() }
        }
        if s.ctx.error != nil { CGPDFScannerStop(scanner); return false }
        return true
    }
    /// The state for a callback, or nil when the budget is spent.
    static func go(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) -> State? {
        let s = st(info); return tick(scanner, s) ? s : nil
    }

    static func paint(_ sc: State, fill: Bool, stroke: Bool) {
        defer { sc.path.removeAll() }
        guard !sc.path.isEmpty, sc.out.paints.count < maxPaints else { return }
        let pts = sc.path.map { map(sc, $0) }
        let xs = pts.map { $0.x }, ys = pts.map { $0.y }
        guard onPage(xs), onPage(ys) else { return }
        sc.out.paints.append(RLPaint(x0: xs.min()!, y0: ys.min()!, x1: xs.max()!, y1: ys.max()!, fill: fill, stroke: stroke,
                                     fc: rgb(sc.gs.fill), sc: rgb(sc.gs.stroke), dash: sc.gs.dash))
    }

    static func show(_ scanner: CGPDFScannerRef, _ sc: State, _ str: CGPDFStringRef) {
        guard let f = sc.gs.font, let bp = CGPDFStringGetBytePtr(str) else { return }
        let len = CGPDFStringGetLength(str)
        guard tick(scanner, sc, len) else { return }
        let bytes = Array(UnsafeBufferPointer(start: bp, count: len))
        let g = sc.gs
        var i = 0
        while i < bytes.count {
            var code: UInt32; let single: Bool
            if f.twoByte, i + 1 < bytes.count { code = UInt32(bytes[i]) << 8 | UInt32(bytes[i + 1]); i += 2; single = false }
            else { code = UInt32(bytes[i]); i += 1; single = true }
            let w0 = (f.widths[code] ?? f.defaultWidth) / 1000
            let trm = CGAffineTransform(a: g.fontSize * g.th, b: 0, c: 0, d: g.fontSize, tx: 0, ty: g.ts).concatenating(sc.tm).concatenating(g.ctm)
            if !g.invisible && sc.out.glyphs.count < maxGlyphs {
                let corners = [CGPoint(x: 0, y: f.desc), CGPoint(x: w0, y: f.desc), CGPoint(x: 0, y: f.asc), CGPoint(x: w0, y: f.asc)].map { $0.applying(trm) }
                let o = CGPoint.zero.applying(trm)
                var t = f.toUni[code]
                if t == nil { t = (code < 0x80 || (!f.twoByte && code < 256)) ? String(UnicodeScalar(UInt8(code))) : "\u{FFFD}" }
                let xs = corners.map { $0.x - sc.pageX }, ys = corners.map { sc.pageH - $0.y }
                let size = sqrt(abs(trm.a * trm.d - trm.b * trm.c))
                // Sizes past 2000 pt or boxes off any page are not text a reader sees.
                if size.isFinite && size > 0 && size <= 2000 && onPage(xs) && onPage(ys) && onPage([o.x - sc.pageX, sc.pageH - o.y]) {
                    sc.out.glyphs.append(RLGlyph(t: t!, x0: xs.min()!, y0: ys.min()!, x1: xs.max()!, y1: ys.max()!,
                                                 ox: o.x - sc.pageX, oy: sc.pageH - o.y, size: size, color: rgb(g.fill), font: f))
                } else { sc.out.dropped += 1 }
            }
            let tx = (w0 * g.fontSize + g.tc + (single && code == 32 ? g.tw : 0)) * g.th
            if tx.isFinite { sc.tm = CGAffineTransform(translationX: tx, y: 0).concatenating(sc.tm) }
        }
    }

    static func nextLine(_ sc: State, _ tx: CGFloat, _ ty: CGFloat) {
        guard finite([tx, ty]) else { return }
        let m = CGAffineTransform(translationX: tx, y: ty).concatenating(sc.tlm)
        guard sane(m) else { return }
        sc.tlm = m; sc.tm = sc.tlm
    }

    static func run(_ sc: State, _ cs: CGPDFContentStreamRef) {
        sc.csStack.append(cs)
        let scanner = CGPDFScannerCreate(cs, sc.table, Unmanaged.passUnretained(sc).toOpaque())
        CGPDFScannerScan(scanner)
        CGPDFScannerRelease(scanner)
        sc.csStack.removeLast()
    }

    /// A text-state number: kept only if finite and moderate.
    static func tnum(_ sc: CGPDFScannerRef, _ old: CGFloat) -> CGFloat { let v = popN(sc, 1)[0]; return finite([v]) ? v : old }

    static let table: CGPDFOperatorTableRef = {
        let t = CGPDFOperatorTableCreate()!
        func on(_ op: String, _ cb: @escaping CGPDFOperatorCallback) { CGPDFOperatorTableSetCallback(t, op, cb) }
        // Operators this reader ignores still count against the budget (a stream of them is work).
        for op in ["w", "J", "j", "M", "ri", "i", "gs", "sh", "d0", "d1", "BX", "EX", "MP", "DP", "BMC", "BDC", "EMC", "ET"] {
            on(op) { sc, i in _ = go(sc, i) }
        }
        on("q") { sc, i in guard let s = go(sc, i) else { return }; if s.stack.count < 512 { s.stack.append(s.gs) } }
        on("Q") { sc, i in guard let s = go(sc, i) else { return }; if let g = s.stack.popLast() { s.gs = g } }
        on("cm") { sc, i in guard let s = go(sc, i) else { return }; let v = popN(sc, 6)
            guard finite(v) else { return }
            let m = CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5]).concatenating(s.gs.ctm)
            if sane(m) { s.gs.ctm = m } }
        on("g") { sc, i in guard let s = go(sc, i) else { return }; s.gs.fill = popN(sc, 1); s.gs.fillN = 1 }
        on("G") { sc, i in guard let s = go(sc, i) else { return }; s.gs.stroke = popN(sc, 1); s.gs.strokeN = 1 }
        on("rg") { sc, i in guard let s = go(sc, i) else { return }; s.gs.fill = popN(sc, 3); s.gs.fillN = 3 }
        on("RG") { sc, i in guard let s = go(sc, i) else { return }; s.gs.stroke = popN(sc, 3); s.gs.strokeN = 3 }
        on("k") { sc, i in guard let s = go(sc, i) else { return }; s.gs.fill = popN(sc, 4); s.gs.fillN = 4 }
        on("K") { sc, i in guard let s = go(sc, i) else { return }; s.gs.stroke = popN(sc, 4); s.gs.strokeN = 4 }
        on("cs") { sc, i in guard let s = go(sc, i) else { return }; var p: UnsafePointer<CChar>?
            if CGPDFScannerPopName(sc, &p) { s.gs.fillN = components(s, String(cString: p!)); s.gs.fill = s.gs.fillN == 4 ? [0, 0, 0, 1] : [CGFloat](repeating: 0, count: max(1, s.gs.fillN)) } }
        on("CS") { sc, i in guard let s = go(sc, i) else { return }; var p: UnsafePointer<CChar>?
            if CGPDFScannerPopName(sc, &p) { s.gs.strokeN = components(s, String(cString: p!)); s.gs.stroke = s.gs.strokeN == 4 ? [0, 0, 0, 1] : [CGFloat](repeating: 0, count: max(1, s.gs.strokeN)) } }
        let scFill: CGPDFOperatorCallback = { sc, i in guard let s = go(sc, i) else { return }; if s.gs.fillN > 0 { s.gs.fill = popN(sc, s.gs.fillN) } }
        let scStroke: CGPDFOperatorCallback = { sc, i in guard let s = go(sc, i) else { return }; if s.gs.strokeN > 0 { s.gs.stroke = popN(sc, s.gs.strokeN) } }
        on("sc", scFill); on("scn", scFill); on("SC", scStroke); on("SCN", scStroke)
        on("d") { sc, i in guard let s = go(sc, i) else { return }; _ = popN(sc, 1); var a: CGPDFArrayRef?
            if CGPDFScannerPopArray(sc, &a), let a { s.gs.dash = CGPDFArrayGetCount(a) > 0 } }
        on("m") { sc, i in guard let s = go(sc, i) else { return }; let v = popN(sc, 2); s.cur = CGPoint(x: v[0], y: v[1]); s.start = s.cur; if s.path.count < 100_000 { s.path.append(s.cur) } }
        on("l") { sc, i in guard let s = go(sc, i) else { return }; let v = popN(sc, 2); s.cur = CGPoint(x: v[0], y: v[1]); if s.path.count < 100_000 { s.path.append(s.cur) } }
        on("c") { sc, i in guard let s = go(sc, i) else { return }; let v = popN(sc, 6); s.cur = CGPoint(x: v[4], y: v[5]); if s.path.count < 100_000 { s.path += [CGPoint(x: v[0], y: v[1]), CGPoint(x: v[2], y: v[3]), s.cur] } }
        on("v") { sc, i in guard let s = go(sc, i) else { return }; let v = popN(sc, 4); s.cur = CGPoint(x: v[2], y: v[3]); if s.path.count < 100_000 { s.path += [CGPoint(x: v[0], y: v[1]), s.cur] } }
        on("y") { sc, i in guard let s = go(sc, i) else { return }; let v = popN(sc, 4); s.cur = CGPoint(x: v[2], y: v[3]); if s.path.count < 100_000 { s.path += [CGPoint(x: v[0], y: v[1]), s.cur] } }
        on("h") { sc, i in guard let s = go(sc, i) else { return }; s.cur = s.start }
        on("re") { sc, i in guard let s = go(sc, i) else { return }; let v = popN(sc, 4)
            if s.path.count < 100_000 { s.path += [CGPoint(x: v[0], y: v[1]), CGPoint(x: v[0] + v[2], y: v[1]), CGPoint(x: v[0] + v[2], y: v[1] + v[3]), CGPoint(x: v[0], y: v[1] + v[3])] }
            s.cur = CGPoint(x: v[0], y: v[1]); s.start = s.cur }
        on("n") { sc, i in go(sc, i)?.path.removeAll() }
        on("W") { sc, i in go(sc, i)?.out.clips += 1 }
        on("W*") { sc, i in go(sc, i)?.out.clips += 1 }
        for op in ["f", "F", "f*"] { on(op) { sc, i in if let s = go(sc, i) { paint(s, fill: true, stroke: false) } } }
        for op in ["S", "s"] { on(op) { sc, i in if let s = go(sc, i) { paint(s, fill: false, stroke: true) } } }
        for op in ["B", "B*", "b", "b*"] { on(op) { sc, i in if let s = go(sc, i) { paint(s, fill: true, stroke: true) } } }
        on("BT") { sc, i in guard let s = go(sc, i) else { return }; s.tm = .identity; s.tlm = .identity }
        on("Tf") { sc, i in guard let s = go(sc, i) else { return }; let v = popN(sc, 1); var p: UnsafePointer<CChar>?
            s.gs.fontSize = v[0].isFinite ? v[0] : 0
            if CGPDFScannerPopName(sc, &p), let cs = s.csStack.last, let obj = CGPDFContentStreamGetResource(cs, "Font", p!) {
                var d: CGPDFDictionaryRef?
                if CGPDFObjectGetValue(obj, .dictionary, &d), let d {
                    let key = unsafeBitCast(d, to: Int.self)
                    if let f = s.ctx.fontCache[key] { s.gs.font = f } else { let f = loadFont(d, s.ctx); s.ctx.fontCache[key] = f; s.gs.font = f }
                }
            } }
        on("Tc") { sc, i in guard let s = go(sc, i) else { return }; s.gs.tc = tnum(sc, s.gs.tc) }
        on("Tw") { sc, i in guard let s = go(sc, i) else { return }; s.gs.tw = tnum(sc, s.gs.tw) }
        on("Tz") { sc, i in guard let s = go(sc, i) else { return }; s.gs.th = tnum(sc, s.gs.th * 100) / 100 }
        on("TL") { sc, i in guard let s = go(sc, i) else { return }; s.gs.tl = tnum(sc, s.gs.tl) }
        on("Ts") { sc, i in guard let s = go(sc, i) else { return }; s.gs.ts = tnum(sc, s.gs.ts) }
        on("Tr") { sc, i in guard let s = go(sc, i) else { return }; s.gs.invisible = popN(sc, 1)[0] == 3 }
        on("Tm") { sc, i in guard let s = go(sc, i) else { return }; let v = popN(sc, 6)
            guard finite(v) else { return }
            s.tlm = CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5]); s.tm = s.tlm }
        on("Td") { sc, i in guard let s = go(sc, i) else { return }; let v = popN(sc, 2); nextLine(s, v[0], v[1]) }
        on("TD") { sc, i in guard let s = go(sc, i) else { return }; let v = popN(sc, 2); if finite(v) { s.gs.tl = -v[1] }; nextLine(s, v[0], v[1]) }
        on("T*") { sc, i in guard let s = go(sc, i) else { return }; nextLine(s, 0, -s.gs.tl) }
        on("Tj") { sc, i in guard let s = go(sc, i) else { return }; var str: CGPDFStringRef?; if CGPDFScannerPopString(sc, &str), let str { show(sc, s, str) } }
        on("'") { sc, i in guard let s = go(sc, i) else { return }; var str: CGPDFStringRef?; if CGPDFScannerPopString(sc, &str), let str { nextLine(s, 0, -s.gs.tl); show(sc, s, str) } }
        on("\"") { sc, i in guard let s = go(sc, i) else { return }; var str: CGPDFStringRef?; let ok = CGPDFScannerPopString(sc, &str); let v = popN(sc, 2)
            if finite(v) { s.gs.tw = v[0]; s.gs.tc = v[1] }; nextLine(s, 0, -s.gs.tl); if ok, let str { show(sc, s, str) } }
        on("TJ") { sc, i in guard let s = go(sc, i) else { return }; var a: CGPDFArrayRef?
            guard CGPDFScannerPopArray(sc, &a), let a else { return }
            let n = CGPDFArrayGetCount(a)
            guard tick(sc, s, n) else { return }
            for j in 0..<n {
                var str: CGPDFStringRef?
                if CGPDFArrayGetString(a, j, &str), let str { show(sc, s, str); if s.ctx.error != nil { return } }
                else if let k = num(a, j), finite([k]) {
                    let dx = -k / 1000 * s.gs.fontSize * s.gs.th
                    if dx.isFinite { s.tm = CGAffineTransform(translationX: dx, y: 0).concatenating(s.tm) }
                }
            } }
        on("Do") { sc, i in guard let s = go(sc, i) else { return }; var p: UnsafePointer<CChar>?
            guard CGPDFScannerPopName(sc, &p), let cs = s.csStack.last, let obj = CGPDFContentStreamGetResource(cs, "XObject", p!) else { return }
            var strm: CGPDFStreamRef?
            guard CGPDFObjectGetValue(obj, .stream, &strm), let strm, let d = CGPDFStreamGetDictionary(strm) else { return }
            let sub = name(d, "Subtype") ?? ""
            if sub == "Image" {
                let pts = [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 0, y: 1), CGPoint(x: 1, y: 1)].map { map(s, $0) }
                let xs = pts.map { $0.x }, ys = pts.map { $0.y }
                if s.out.images.count < 10_000, onPage(xs), onPage(ys) { s.out.images.append(CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)) }
            } else if sub == "Form" {
                let key = unsafeBitCast(strm, to: Int.self)
                guard s.forms.count < maxDepth, !s.forms.contains(key) else { return }
                // Depth and cycles stop recursion; this stops repetition (a form calling a child
                // many times at every level).
                s.formCalls += 1
                if s.formCalls > RLContext.maxFormsPerPage { s.ctx.error = RedlineError("a page draws too many nested forms"); CGPDFScannerStop(sc); return }
                let saved = s.gs, saveTm = s.tm, saveTlm = s.tlm, savePath = s.path, depth = s.stack.count
                var m: CGPDFArrayRef?
                if CGPDFDictionaryGetArray(d, "Matrix", &m), let m, CGPDFArrayGetCount(m) == 6 {
                    let v = (0..<6).map { num(m, $0) ?? 0 }
                    if finite(v) {
                        let mm = CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5]).concatenating(s.gs.ctm)
                        if sane(mm) { s.gs.ctm = mm }
                    }
                }
                var res: CGPDFDictionaryRef?
                _ = CGPDFDictionaryGetDictionary(d, "Resources", &res)
                s.path = []
                s.forms.append(key)
                let fcs = CGPDFContentStreamCreateWithStream(strm, res ?? d, cs)
                run(s, fcs)
                CGPDFContentStreamRelease(fcs)
                s.forms.removeLast()
                s.tm = saveTm; s.tlm = saveTlm; s.path = savePath
                if s.stack.count > depth { s.stack.removeLast(s.stack.count - depth) }   // unbalanced q inside the form
                s.gs = saved
                if s.ctx.error != nil { CGPDFScannerStop(sc) }
            } }
        return t
    }()

    // MARK: - Annotations with text (sticky notes, free text)

    static func notes(_ page: CGPDFPage, _ sc: State) -> [RLNote] {
        guard let pd = page.dictionary else { return [] }
        var annots: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(pd, "Annots", &annots), let annots else { return [] }
        var out: [RLNote] = []
        for i in 0..<min(CGPDFArrayGetCount(annots), 2000) {
            var a: CGPDFDictionaryRef?
            guard CGPDFArrayGetDictionary(annots, i, &a), let ad = a else { continue }
            let sub = name(ad, "Subtype") ?? ""
            guard sub == "Text" || sub == "FreeText" else { continue }
            if let fl = safeInt(num(ad, "F")), fl & 2 != 0 { continue }
            guard let text = string(ad, "Contents")?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { continue }
            var rect: CGPDFArrayRef?
            guard CGPDFDictionaryGetArray(ad, "Rect", &rect), let rect else { continue }
            let r = (0..<4).map { num(rect, $0) ?? 0 }
            guard finite(r) else { continue }
            let box = CGRect(x: min(r[0], r[2]) - sc.pageX, y: sc.pageH - max(r[1], r[3]), width: abs(r[2] - r[0]), height: abs(r[3] - r[1]))
            out.append(RLNote(rect: box, author: string(ad, "T") ?? "", text: text))
        }
        return out
    }
}
