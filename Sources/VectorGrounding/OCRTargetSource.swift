import Foundation
import CoreGraphics
import VectorCore

/// A text line found by `OCRTargetSource.find(text:)`.
public struct TextMatch: Sendable {
    public var target: Target          // role "text", frame = the matched text's box (global points)
    public var score: Double           // fuzzy match score 0...1
    public var lineText: String        // the whole recognised line
    public var point: CGPoint { clickPoint(target.frame) }
}

/// Text recognition as a target source: every recognised line of the frontmost window becomes a
/// `Target` with role "text", label = the string, frame = its box in global screen coordinates,
/// origin `.textRecognition`, refs from `refBase` (20000). Press one by clicking its frame centre.
public final class OCRTargetSource: TargetSource {
    public let origin: TargetOrigin = .textRecognition
    public static let defaultRefBase = 20000
    public let refBase: Int
    public let recognizer: TextRecognizer
    /// Supplies the image to read; defaults to capturing the frontmost window.
    public var capture: () async throws -> CapturedWindow
    /// Lines below this Vision confidence are dropped.
    public var minConfidence: Float = 0.3

    public private(set) var lastCapture: CapturedWindow?
    public private(set) var lastLines: [RecognizedLine] = []
    public private(set) var lastTargets: [Target] = []
    public private(set) var lastRecognizeSeconds: Double = 0

    public init(refBase: Int = OCRTargetSource.defaultRefBase, recognizer: TextRecognizer = .shared,
                warmUp: Bool = true,
                capture: @escaping () async throws -> CapturedWindow = { try await WindowCapture.frontmostWindow() }) {
        self.refBase = refBase; self.recognizer = recognizer; self.capture = capture
        if warmUp { recognizer.warmUp() }
    }

    public func snapshot() async throws -> ScreenSnapshot {
        let cap = try await capture()
        return try read(cap)
    }

    /// Recognise a given capture (live or recorded) and remember it for `find`.
    @discardableResult
    public func read(_ cap: CapturedWindow) throws -> ScreenSnapshot {
        let t0 = CFAbsoluteTimeGetCurrent()
        let lines = try recognizer.recognize(cap.image).filter { $0.confidence >= minConfidence }
        lastRecognizeSeconds = CFAbsoluteTimeGetCurrent() - t0
        lastCapture = cap
        lastLines = lines
        lastTargets = Self.targets(from: lines, geometry: cap.geometry, refBase: refBase)
        return ScreenSnapshot(appName: cap.appName, bundleID: cap.bundleID, pid: cap.pid,
                              windowTitle: cap.windowTitle, targets: lastTargets)
    }

    /// Lines to targets, in reading order, refs counting up from `refBase`.
    public static func targets(from lines: [RecognizedLine], geometry: CaptureGeometry,
                               refBase: Int = defaultRefBase) -> [Target] {
        lines.enumerated().map { i, l in
            Target(ref: refBase + i, role: "text", label: l.string,
                   frame: geometry.globalRect(visionNormalized: l.visionBox), origin: .textRecognition)
        }
    }

    /// Best fuzzy match for `text` among the last read lines (reads the screen first if nothing was read yet,
    /// or if `refresh` is true). The frame is narrowed to the matched words when the line holds more text.
    public func find(text: String, threshold: Double = 0.75, refresh: Bool = false) async throws -> TextMatch? {
        if refresh || lastCapture == nil { _ = try await snapshot() }
        return findInLast(text: text, threshold: threshold)
    }

    /// `find` without touching the screen: searches the last read capture only.
    public func findInLast(text: String, threshold: Double = 0.75) -> TextMatch? {
        guard let geo = lastCapture?.geometry else { return nil }
        return Self.find(text: text, lines: lastLines, geometry: geo, refBase: refBase, threshold: threshold)
    }

    public static func find(text: String, lines: [RecognizedLine], geometry: CaptureGeometry,
                            refBase: Int = defaultRefBase, threshold: Double = 0.75) -> TextMatch? {
        // Prefer higher score; break ties by the shorter line (a label alone beats a sentence containing it).
        var best: (Int, Double)? = nil
        for (i, l) in lines.enumerated() {
            let s = FuzzyMatch.score(query: text, candidate: l.string)
            guard s >= threshold else { continue }
            if let b = best {
                if s > b.1 + 1e-9 || (abs(s - b.1) < 1e-9 && l.string.count < lines[b.0].string.count) { best = (i, s) }
            } else { best = (i, s) }
        }
        guard let (i, s) = best else { return nil }
        let line = lines[i]
        let box = line.visionBox(matching: text)
        let t = Target(ref: refBase + i, role: "text", label: line.string,
                       frame: geometry.globalRect(visionNormalized: box), origin: .textRecognition)
        return TextMatch(target: t, score: s, lineText: line.string)
    }
}
