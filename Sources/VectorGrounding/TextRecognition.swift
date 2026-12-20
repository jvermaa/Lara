import Foundation
import CoreGraphics
import CoreText
import Vision

/// One line of recognised text, in the image's Vision space (normalised, bottom-left origin).
public struct RecognizedLine: @unchecked Sendable {
    public var string: String
    public var confidence: Float
    public var visionBox: CGRect
    /// The Vision candidate, kept so a substring's own box can be asked for.
    let candidate: VNRecognizedText?

    public init(string: String, confidence: Float = 1, visionBox: CGRect) {
        self.string = string; self.confidence = confidence; self.visionBox = visionBox; self.candidate = nil
    }
    init(candidate: VNRecognizedText, box: CGRect) {
        self.string = candidate.string; self.confidence = candidate.confidence; self.visionBox = box
        self.candidate = candidate
    }

    /// Box of the part of the line that best matches `query` (falls back to the whole line).
    public func visionBox(matching query: String) -> CGRect {
        guard let cand = candidate else { return visionBox }
        let s = string
        let lowered = s.lowercased()
        let q = query.lowercased().trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, lowered.count > q.count, let r = lowered.range(of: q) else { return visionBox }
        // Map the range back onto the original string (lowercasing keeps indices for these scripts in practice).
        let lo = s.index(s.startIndex, offsetBy: lowered.distance(from: lowered.startIndex, to: r.lowerBound))
        let hi = s.index(lo, offsetBy: q.count, limitedBy: s.endIndex) ?? s.endIndex
        if let obs = try? cand.boundingBox(for: lo..<hi) { return obs.boundingBox }
        return visionBox
    }
}

/// Apple Vision text recognition (accurate level). Warm it up once: the first call per process is slow.
public final class TextRecognizer: @unchecked Sendable {
    public static let shared = TextRecognizer()
    public var level: VNRequestTextRecognitionLevel = .accurate
    public var usesLanguageCorrection = true
    public private(set) var warmedUp = false
    public private(set) var warmUpSeconds: Double = 0
    private let lock = NSLock()

    public init() {}

    /// Run one recognition on a small rendered image so the model is loaded before the first real call.
    @discardableResult
    public func warmUp() -> Double {
        lock.lock(); defer { lock.unlock() }
        if warmedUp { return warmUpSeconds }
        let t0 = CFAbsoluteTimeGetCurrent()
        if let img = renderTextImage([("Warm up", CGPoint(x: 20, y: 20))], size: CGSize(width: 320, height: 90)) {
            _ = try? recognizeLocked(img)
        }
        warmUpSeconds = CFAbsoluteTimeGetCurrent() - t0
        warmedUp = true
        return warmUpSeconds
    }

    public func recognize(_ image: CGImage) throws -> [RecognizedLine] {
        lock.lock(); defer { lock.unlock() }
        return try recognizeLocked(image)
    }

    /// Set when the accurate level failed in this process (seen: a broken per-process e5rt model cache)
    /// and recognition fell back to the fast level.
    public private(set) var fellBackToFast = false
    public private(set) var lastError: String?

    private func recognizeLocked(_ image: CGImage) throws -> [RecognizedLine] {
        if level == .accurate && !fellBackToFast {
            do { return try recognizeLocked(image, level: .accurate) }
            catch {
                lastError = "\(error)"
                fellBackToFast = true
            }
        }
        return try recognizeLocked(image, level: fellBackToFast ? .fast : level)
    }

    private func recognizeLocked(_ image: CGImage, level: VNRequestTextRecognitionLevel) throws -> [RecognizedLine] {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = level
        req.usesLanguageCorrection = usesLanguageCorrection
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([req])
        return (req.results ?? []).compactMap { obs in
            guard let top = obs.topCandidates(1).first else { return nil }
            return RecognizedLine(candidate: top, box: obs.boundingBox)
        }
    }
}

/// Render black text on white into an RGB image. Positions are top-left pixel origins of each string's
/// line box; font size in pixels. Used for warm-up and for offline tests.
public func renderTextImage(_ items: [(String, CGPoint)], size: CGSize, fontSize: CGFloat = 36) -> CGImage? {
    let w = Int(size.width), h = Int(size.height)
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    let font = CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
    for (text, origin) in items {
        let attr = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0, green: 0, blue: 0, alpha: 1),
        ])
        let line = CTLineCreateWithAttributedString(attr)
        // CG origin is bottom-left; baseline sits ascent below the top of the line box.
        let ascent = CTFontGetAscent(font)
        ctx.textPosition = CGPoint(x: origin.x, y: CGFloat(h) - origin.y - ascent)
        CTLineDraw(line, ctx)
    }
    return ctx.makeImage()
}

/// Pixel rect (top-left origin) that `renderTextImage` gives one string.
public func renderedTextRect(_ text: String, at origin: CGPoint, fontSize: CGFloat = 36) -> CGRect {
    let font = CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
    let attr = NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
    let line = CTLineCreateWithAttributedString(attr)
    let width = CTLineGetTypographicBounds(line, nil, nil, nil)
    return CGRect(x: origin.x, y: origin.y, width: CGFloat(width), height: CTFontGetAscent(font) + CTFontGetDescent(font))
}
