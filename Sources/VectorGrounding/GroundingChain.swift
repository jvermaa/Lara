import Foundation
import CoreGraphics
import VectorCore

public enum GroundingTier: String, Codable, Sendable, CaseIterable {
    case accessibility, ocr, vision
}

/// One tier's try at a query.
public struct TierAttempt: Codable, Sendable {
    public var tier: GroundingTier
    public var found: Bool
    public var seconds: Double          // this tier's own time (OCR includes the window capture)
    public var note: String?
}

/// What the chain found, and which tier answered.
public struct GroundingResult: Sendable {
    public var tier: GroundingTier?     // nil = no tier found it
    public var target: Target?          // AX target as given, or an OCR/vision target (role "text"/"visual")
    public var point: CGPoint?          // where to click, global screen points
    public var score: Double            // fuzzy score for AX/OCR, 1 for vision
    public var attempts: [TierAttempt]
    public var totalSeconds: Double { attempts.reduce(0) { $0 + $1.seconds } }
    public var found: Bool { point != nil }
}

/// Tries accessibility targets first, then text recognition, then the vision model.
/// The screen is captured once per query and shared by OCR and vision.
public final class GroundingChain {
    public var ocr: OCRTargetSource?
    public var vision: VisionModelGrounder?
    public var capture: () async throws -> CapturedWindow
    public var accessibilityThreshold = 0.8
    public var ocrThreshold = 0.75

    public init(ocr: OCRTargetSource? = OCRTargetSource(), vision: VisionModelGrounder? = VisionModelGrounder(),
                capture: @escaping () async throws -> CapturedWindow = { try await WindowCapture.frontmostWindow() }) {
        self.ocr = ocr; self.vision = vision; self.capture = capture
    }

    /// - Parameters:
    ///   - text: the words to look for (a label as the user said it).
    ///   - description: what the vision model is told; defaults to `"<text>"`.
    ///   - accessibility: targets already read from the accessibility tree (may be empty).
    ///   - tiers: which tiers to try, in chain order.
    public func locate(text: String, description: String? = nil, accessibility: [Target] = [],
                       tiers: [GroundingTier] = GroundingTier.allCases) async -> GroundingResult {
        var attempts: [TierAttempt] = []
        var cap: CapturedWindow? = nil
        var captureSeconds = 0.0
        func getCapture() async throws -> CapturedWindow {
            if let c = cap { return c }
            let t0 = CFAbsoluteTimeGetCurrent()
            let c = try await capture()
            captureSeconds = CFAbsoluteTimeGetCurrent() - t0
            cap = c
            return c
        }

        for tier in tiers {
            let t0 = CFAbsoluteTimeGetCurrent()
            switch tier {
            case .accessibility:
                let usable = accessibility.filter { !$0.isSecure && !$0.label.isEmpty && $0.frame.width > 0 }
                if let (i, s) = FuzzyMatch.best(text, in: usable, threshold: accessibilityThreshold, label: { $0.label }) {
                    let t = usable[i]
                    attempts.append(TierAttempt(tier: tier, found: true, seconds: CFAbsoluteTimeGetCurrent() - t0,
                                                note: String(format: "score %.2f", s)))
                    return GroundingResult(tier: tier, target: t, point: clickPoint(t.frame), score: s, attempts: attempts)
                }
                attempts.append(TierAttempt(tier: tier, found: false, seconds: CFAbsoluteTimeGetCurrent() - t0,
                                            note: "\(usable.count) targets, no match"))
            case .ocr:
                guard let ocr else { continue }
                do {
                    let c = try await getCapture()
                    try ocr.read(c)
                    let m = ocr.findInLast(text: text, threshold: ocrThreshold)
                    let secs = CFAbsoluteTimeGetCurrent() - t0
                    let note = String(format: "capture %.3fs, %d lines", captureSeconds, ocr.lastLines.count)
                    attempts.append(TierAttempt(tier: tier, found: m != nil, seconds: secs, note: note))
                    if let m { return GroundingResult(tier: tier, target: m.target, point: m.point, score: m.score, attempts: attempts) }
                } catch {
                    attempts.append(TierAttempt(tier: tier, found: false, seconds: CFAbsoluteTimeGetCurrent() - t0,
                                                note: "\(error)"))
                }
            case .vision:
                guard let vision else { continue }
                do {
                    let c = try await getCapture()
                    let a = try await vision.locate(description ?? "\"\(text)\"", in: c)
                    attempts.append(TierAttempt(tier: tier, found: a.found, seconds: CFAbsoluteTimeGetCurrent() - t0,
                                                note: "\(a.promptTokens) prompt tokens"))
                    if a.found, let p = a.point {
                        return GroundingResult(tier: tier, target: a.target, point: p, score: 1, attempts: attempts)
                    }
                } catch {
                    attempts.append(TierAttempt(tier: tier, found: false, seconds: CFAbsoluteTimeGetCurrent() - t0,
                                                note: "\(error)"))
                }
            }
        }
        return GroundingResult(tier: nil, target: nil, point: nil, score: 0, attempts: attempts)
    }
}
