import XCTest
import CoreGraphics
import ImageIO
import CryptoKit
import VectorCore
@testable import VectorGrounding

/// One labelled control from a recorded accessibility dump: the ground truth.
struct TruthControl {
    var role: String
    var label: String
    var labelSource: String     // "title" or "desc"
    var frame: CGRect
}

/// Parser for ax_dumps/*/before_full.txt lines:
/// `<indent>[n] Role(Subrole) title="…" desc="…" value="…" (x,y,w,h) flags`
enum DumpParser {
    static let lineRE = try! NSRegularExpression(pattern: #"^( *)\[(\d+)\] ([A-Za-z]+)(?:\(([A-Za-z]+)\))?(.*)\((-?\d+),(-?\d+),(-?\d+),(-?\d+)\)( [a-z,]+)?$"#)
    static let attrRE = try! NSRegularExpression(pattern: #"(title|desc|value)="((?:[^"\\]|\\.)*)""#)
    static let roles: Set<String> = ["Button", "CheckBox", "RadioButton", "PopUpButton", "MenuButton", "Link",
                                     "TextField", "ComboBox", "Image", "DisclosureTriangle", "Tab"]

    /// Returns the window frame and the visible, labelled, enabled controls.
    static func parse(_ text: String) -> (window: CGRect, controls: [TruthControl])? {
        var window: CGRect? = nil
        var clipStack: [(depth: Int, frame: CGRect)] = []
        var out: [TruthControl] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let s = String(line)
            let ns = s as NSString
            guard let m = lineRE.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { continue }
            func g(_ i: Int) -> String { m.range(at: i).location == NSNotFound ? "" : ns.substring(with: m.range(at: i)) }
            let depth = g(1).count
            let role = g(3)
            let frame = CGRect(x: Double(g(6))!, y: Double(g(7))!, width: Double(g(8))!, height: Double(g(9))!)
            let flags = g(10)
            if window == nil { window = frame; continue }
            while let last = clipStack.last, last.depth >= depth { clipStack.removeLast() }
            if role == "ScrollArea" || role == "WebArea" { clipStack.append((depth, frame)) }
            guard roles.contains(role), !flags.contains("disabled"), frame.width >= 6, frame.height >= 6 else { continue }
            let mid = g(5) as NSString
            var attrs: [String: String] = [:]
            for a in attrRE.matches(in: g(5), range: NSRange(location: 0, length: mid.length)) {
                attrs[mid.substring(with: a.range(at: 1))] = mid.substring(with: a.range(at: 2))
            }
            var label = attrs["title"] ?? "", source = "title"
            if label.trimmingCharacters(in: .whitespaces).isEmpty { label = attrs["desc"] ?? ""; source = "desc" }
            label = label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard label.count >= 2, label.count <= 40, label.rangeOfCharacter(from: .letters) != nil else { continue }
            if role == "Image" && source != "title" { continue }
            let w = window!
            guard w.contains(frame), clipStack.allSatisfy({ $0.frame.insetBy(dx: -1, dy: -1).contains(frame) }) else { continue }
            out.append(TruthControl(role: role, label: label, labelSource: source, frame: frame))
        }
        guard let w = window else { return nil }
        return (w, out)
    }
}

struct Frame {
    var name: String           // scenario name only (no screen text)
    var cap: CapturedWindow
    var controls: [TruthControl]
}

func loadFrames(root: URL) throws -> [Frame] {
    let fm = FileManager.default
    var dirs: [(String, URL)] = []
    let ax = root.appendingPathComponent("ax_dumps")
    for scen in try fm.contentsOfDirectory(atPath: ax.path).sorted() where scen != "extra" {
        dirs.append((scen, ax.appendingPathComponent(scen).appendingPathComponent("run1")))
    }
    let extra = ax.appendingPathComponent("extra")
    for scen in (try? fm.contentsOfDirectory(atPath: extra.path).sorted()) ?? [] {
        let d = extra.appendingPathComponent(scen)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: d.path, isDirectory: &isDir), isDir.boolValue else { continue }
        for n in try fm.contentsOfDirectory(atPath: d.path).sorted() { dirs.append(("extra-\(scen)", d.appendingPathComponent(n))) }
    }
    var seen = Set<String>(), frames: [Frame] = []
    for (name, d) in dirs {
        let png = d.appendingPathComponent("before.png"), txt = d.appendingPathComponent("before_full.txt")
        guard let data = try? Data(contentsOf: png), let text = try? String(contentsOf: txt, encoding: .utf8) else { continue }
        let digest = Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard seen.insert(digest).inserted else { continue }      // identical recorded frame
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil),
              let (window, controls) = DumpParser.parse(text) else { continue }
        frames.append(Frame(name: name, cap: .fromImage(img, windowFrame: window, appName: name), controls: controls))
    }
    return frames
}

func rolePhrase(_ role: String) -> String {
    switch role {
    case "Button": return "button"
    case "CheckBox": return "checkbox"
    case "RadioButton": return "segmented / radio button"
    case "PopUpButton": return "pop-up menu button"
    case "MenuButton": return "menu button"
    case "Link": return "link"
    case "TextField", "ComboBox": return "text field"
    case "Image": return "icon"
    case "DisclosureTriangle": return "disclosure triangle"
    case "Tab": return "tab"
    default: return "control"
    }
}

/// Measures each tier on the recorded frames. VECTOR_GROUNDING_EVAL=1 (vision tier also needs the server);
/// VECTOR_GROUNDING_VISION_PER_FRAME (default 5) caps the vision queries per frame.
final class GroundingEvalTests: XCTestCase {
    struct Case { var frame: String; var role: String; var source: String; var hits: [String: Bool] = [:]
        var found: [String: Bool] = [:]; var secs: [String: Double] = [:]; var missDist: [String: Double] = [:] }

    func testMeasureAccuracy() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["VECTOR_GROUNDING_EVAL"] == "1", "set VECTOR_GROUNDING_EVAL=1")
        let cfg = VectorConfig.fromEnvironment()
        let frames = try loadFrames(root: cfg.repoRoot)
        XCTAssertFalse(frames.isEmpty)
        let ocrThreshold = Double(env["VECTOR_GROUNDING_OCR_THRESHOLD"] ?? "") ?? 0.75
        let perFrameVision = Int(env["VECTOR_GROUNDING_VISION_PER_FRAME"] ?? "") ?? 5
        let vision = VisionModelGrounder(config: cfg)
        let visionUp = await vision.isAvailable()

        let rec = TextRecognizer()
        let warm = rec.warmUp()
        let ocr = OCRTargetSource(recognizer: rec, warmUp: false)
        let chain = GroundingChain(ocr: nil, vision: nil)   // AX matcher only

        var cases: [Case] = []
        var ocrReadSecs: [Double] = []
        var logLines: [String] = []
        var ocrLog: [String] = []

        for f in frames {
            // Hit = point inside the true frame, or inside another control with the same role and label (duplicates).
            func isHit(_ p: CGPoint?, _ c: TruthControl) -> Bool {
                guard let p else { return false }
                return f.controls.contains { $0.role == c.role && FuzzyMatch.normalize($0.label) == FuzzyMatch.normalize(c.label)
                                             && $0.frame.contains(p) }
            }
            func dist(_ p: CGPoint, _ r: CGRect) -> Double { hypot(Double(p.x - r.midX), Double(p.y - r.midY)) }

            let t0 = CFAbsoluteTimeGetCurrent()
            try ocr.read(f.cap)
            ocrReadSecs.append(CFAbsoluteTimeGetCurrent() - t0)

            let axTargets = f.controls.enumerated().map { i, c in Target(ref: i, role: c.role, label: c.label, frame: c.frame) }
            let stride = max(1, f.controls.count / max(1, perFrameVision))
            for (i, c) in f.controls.enumerated() {
                var k = Case(frame: f.name, role: c.role, source: c.labelSource)
                // Tier 1: accessibility matcher over the dump's own controls.
                let a0 = CFAbsoluteTimeGetCurrent()
                let ax = await chain.locate(text: c.label, accessibility: axTargets, tiers: [.accessibility])
                k.secs["ax"] = CFAbsoluteTimeGetCurrent() - a0
                k.found["ax"] = ax.found; k.hits["ax"] = isHit(ax.point, c)
                // Tier 2: OCR find (recognition time is per frame, added to latency below).
                let o0 = CFAbsoluteTimeGetCurrent()
                let m = ocr.findInLast(text: c.label, threshold: ocrThreshold)
                k.secs["ocr"] = CFAbsoluteTimeGetCurrent() - o0 + ocrReadSecs.last!
                k.found["ocr"] = m != nil; k.hits["ocr"] = isHit(m?.point, c)
                if let p = m?.point, !(k.hits["ocr"]!) { k.missDist["ocr"] = dist(p, c.frame) }
                if !(k.hits["ocr"]!) {
                    let bestLine = ocr.lastLines.max { FuzzyMatch.score(query: c.label, candidate: $0.string) < FuzzyMatch.score(query: c.label, candidate: $1.string) }
                    ocrLog.append(#"{"frame":"\#(f.name)","role":"\#(c.role)","src":"\#(c.labelSource)","label":\#(jsonString(c.label)),"truth":"\#(c.frame)","found":\#(m != nil),"pt":"\#(m?.point.debugDescription ?? "")","line":\#(jsonString(m?.lineText ?? "")),"best":\#(jsonString(bestLine?.string ?? "")),"bestScore":\#(bestLine.map { FuzzyMatch.score(query: c.label, candidate: $0.string) } ?? 0)}"#)
                }
                // Tier 3: vision model, on a spread sample.
                if visionUp, i % stride == 0, i / stride < perFrameVision {
                    let desc = "the \"\(c.label)\" \(rolePhrase(c.role))"
                    do {
                        let v = try await vision.locate(desc, in: f.cap)
                        k.secs["vision"] = v.seconds
                        k.found["vision"] = v.found; k.hits["vision"] = isHit(v.point, c)
                        if let p = v.point, !(k.hits["vision"]!) { k.missDist["vision"] = dist(p, c.frame) }
                        // Chain without AX (the case AX cannot see): OCR if it answered, else vision.
                        let useOCR = k.found["ocr"]!
                        k.hits["chain"] = useOCR ? k.hits["ocr"]! : k.hits["vision"]!
                        k.found["chain"] = useOCR || v.found
                        k.secs["chain"] = k.secs["ocr"]! + (useOCR ? 0 : v.seconds)
                        k.found["chain_ocr_tier"] = useOCR
                        logLines.append(#"{"frame":"\#(f.name)","role":"\#(c.role)","label":\#(jsonString(c.label)),"truth":"\#(c.frame)","vision":"\#(v.point.map { "\($0)" } ?? "nil")","raw":\#(jsonString(v.rawText)),"ocr":"\#(m?.point.debugDescription ?? "nil")","secs":\#(v.seconds)}"#)
                    } catch {
                        k.found["vision"] = false; k.hits["vision"] = false; k.secs["vision"] = 0
                        logLines.append(#"{"frame":"\#(f.name)","error":\#(jsonString("\(error)"))}"#)
                    }
                }
                cases.append(k)
            }
        }

        // Detailed log (holds screen text) goes to the git-ignored logs directory only.
        try? FileManager.default.createDirectory(at: cfg.logsDirectory, withIntermediateDirectories: true)
        try? logLines.joined(separator: "\n").write(to: cfg.logsDirectory.appendingPathComponent("grounding_eval.jsonl"),
                                                    atomically: true, encoding: .utf8)
        try? ocrLog.joined(separator: "\n").write(to: cfg.logsDirectory.appendingPathComponent("grounding_ocr_misses.jsonl"),
                                                  atomically: true, encoding: .utf8)

        // Aggregates only (no screen text) to app/tmp/numbers/grounding.md.
        func median(_ v: [Double]) -> Double { let s = v.sorted(); return s.isEmpty ? 0 : s[s.count / 2] }
        func p90(_ v: [Double]) -> Double { let s = v.sorted(); return s.isEmpty ? 0 : s[min(s.count - 1, Int(Double(s.count) * 0.9))] }
        func row(_ tier: String, _ cs: [Case]) -> String {
            let sub = cs.filter { $0.hits[tier] != nil }
            let n = sub.count, hit = sub.filter { $0.hits[tier]! }.count, found = sub.filter { $0.found[tier]! }.count
            let wrong = found - hit
            let secs = sub.compactMap { $0.secs[tier] }
            return String(format: "| %@ | %d | %d (%.0f%%) | %d | %d | %.3f | %.3f |", tier, n, hit, n > 0 ? 100.0 * Double(hit) / Double(n) : 0,
                          n - found, wrong, median(secs), p90(secs))
        }
        let header = "| tier | queries | hits | not found | found but wrong spot | median s | p90 s |\n|---|---|---|---|---|---|---|"
        let visionCases = cases.filter { $0.hits["vision"] != nil }
        var md = "# grounding agent numbers\n\nMeasured \(ISO8601DateFormatter().string(from: Date())) on \(frames.count) distinct recorded frames "
        md += "(ax_dumps, deduplicated by image hash), \(cases.count) labelled enabled on-screen controls "
        md += "(Button, CheckBox, RadioButton, PopUpButton, MenuButton, Link, TextField, ComboBox, titled Image, ...).\n"
        md += "Hit = returned click point inside the control's true accessibility frame (or a same-role same-label duplicate's).\n"
        md += String(format: "OCR warm-up (first call, this process): %.2f s. OCR level used: %@, match threshold %.2f. Recognition per frame: median %.3f s, max %.3f s.\n",
                     warm, rec.fellBackToFast ? "fast (accurate failed)" : "accurate", ocrThreshold, median(ocrReadSecs), ocrReadSecs.max() ?? 0)
        md += "Vision: llama-server 127.0.0.1:8791 Qwen3.6-35B-A3B + mmproj, JPEG max side \(vision.maxImageSide), JSON-schema reply, 0-1000 coords. "
        md += visionUp ? "Sampled \(perFrameVision) controls per frame.\n\n" : "SERVER/PROJECTOR NOT AVAILABLE: vision not measured.\n\n"
        md += "## All controls\n\n\(header)\n\(row("ax", cases))\n\(row("ocr", cases))\n\n"
        md += "## Vision sample (same controls for every tier)\n\n\(header)\n\(row("ax", visionCases))\n\(row("ocr", visionCases))\n\(row("vision", visionCases))\n\(row("chain", visionCases))\n\n"
        md += "chain = OCR, then vision when OCR finds nothing (accessibility withheld, i.e. the case AX cannot see). "
        md += "OCR answered \(visionCases.filter { $0.found["chain_ocr_tier"] == true }.count) of \(visionCases.count), vision the rest.\n\n"
        md += "## By role (hit rate)\n\n| role | n | ocr | vision n | vision |\n|---|---|---|---|---|\n"
        for role in Set(cases.map(\.role)).sorted() {
            let cs = cases.filter { $0.role == role }, vs = cs.filter { $0.hits["vision"] != nil }
            md += String(format: "| %@ | %d | %.0f%% | %d | %@ |\n", role, cs.count,
                         100.0 * Double(cs.filter { $0.hits["ocr"]! }.count) / Double(cs.count), vs.count,
                         vs.isEmpty ? "-" : String(format: "%.0f%%", 100.0 * Double(vs.filter { $0.hits["vision"]! }.count) / Double(vs.count)))
        }
        md += "\n## By label source (label visible as text vs accessibility description only)\n\n| source | n | ocr | vision |\n|---|---|---|---|\n"
        for src in ["title", "desc"] {
            let cs = cases.filter { $0.source == src }, vs = cs.filter { $0.hits["vision"] != nil }
            guard !cs.isEmpty else { continue }
            md += String(format: "| %@ | %d | %.0f%% | %@ |\n", src, cs.count, 100.0 * Double(cs.filter { $0.hits["ocr"]! }.count) / Double(cs.count),
                         vs.isEmpty ? "-" : String(format: "%.0f%% of %d", 100.0 * Double(vs.filter { $0.hits["vision"]! }.count) / Double(vs.count), vs.count))
        }
        md += "\n## By scenario (hit rate)\n\n| scenario | n | ocr | vision |\n|---|---|---|---|\n"
        for sc in Set(cases.map { $0.frame }).sorted() {
            let cs = cases.filter { $0.frame == sc }, vs = cs.filter { $0.hits["vision"] != nil }
            md += String(format: "| %@ | %d | %.0f%% | %@ |\n", sc, cs.count, 100.0 * Double(cs.filter { $0.hits["ocr"]! }.count) / Double(cs.count),
                         vs.isEmpty ? "-" : String(format: "%.0f%% of %d", 100.0 * Double(vs.filter { $0.hits["vision"]! }.count) / Double(vs.count), vs.count))
        }
        let od = cases.compactMap { $0.missDist["ocr"] }, vd = cases.compactMap { $0.missDist["vision"] }
        md += String(format: "\nWrong-spot distance from the true centre (points): OCR median %.0f (n %d), vision median %.0f (n %d).\n",
                     median(od), od.count, median(vd), vd.count)
        let numbers = cfg.tempDirectory.appendingPathComponent("numbers")
        try? FileManager.default.createDirectory(at: numbers, withIntermediateDirectories: true)
        try md.write(to: numbers.appendingPathComponent("grounding.md"), atomically: true, encoding: .utf8)
        print(md)
    }
}

func jsonString(_ s: String) -> String {
    let d = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data("[\"\"]".utf8)
    let a = String(decoding: d, as: UTF8.self)
    return String(a.dropFirst().dropLast())
}
