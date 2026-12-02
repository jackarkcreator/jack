// Harness for tests/redline/run.sh: runs the review-printout detector and the redline rebuild
// directly (compiled with Sources/RedlineScanner.swift, RedlineRebuildEngine.swift and
// DocxWriter.swift), so a hostile PDF is checked against the new code even where the app's
// ordinary path would take over. Prints one line:
//   detector=<true|false> detect_s=<seconds> result=<rebuilt|fallback: reason> total_s=<seconds>
// A Swift trap ends the process on a signal; run.sh treats that, or a hang, as a failure.
//   robust in.pdf out.docx
import Foundation
import PDFKit

let a = CommandLine.arguments
guard a.count == 3, let doc = PDFDocument(url: URL(fileURLWithPath: a[1])), let cg = doc.documentRef else {
    print("result=fallback: unreadable"); exit(0)
}
let t0 = Date()
let found = MarkupPrintDetector.looksLikeMarkupPrint(cg)
let t1 = Date()
var result: String
do {
    _ = try RedlineRebuildEngine.rebuild(doc, to: URL(fileURLWithPath: a[2]), title: "t")
    result = "rebuilt"
} catch let e as RedlineError { result = "fallback: \(e.reason)" } catch { result = "fallback: \(error)" }
print(String(format: "detector=%@ detect_s=%.2f result=%@ total_s=%.2f", "\(found)", t1.timeIntervalSince(t0), result, Date().timeIntervalSince(t0)))
