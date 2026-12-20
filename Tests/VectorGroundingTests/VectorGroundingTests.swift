import XCTest
import CoreGraphics
import ImageIO
import VectorCore
@testable import VectorGrounding

final class GeometryTests: XCTestCase {
    let geo = CaptureGeometry(windowFrame: CGRect(x: 100, y: 50, width: 600, height: 300),
                              imageSize: CGSize(width: 1200, height: 600))

    func testVisionBoxBottomLeftToGlobalTopLeft() {
        // Bottom-left quarter of the image in Vision space is the lower-left of the window on screen.
        let r = geo.globalRect(visionNormalized: CGRect(x: 0, y: 0, width: 0.5, height: 0.5))
        XCTAssertEqual(r, CGRect(x: 100, y: 200, width: 300, height: 150))
        let top = geo.globalRect(visionNormalized: CGRect(x: 0.25, y: 0.9, width: 0.1, height: 0.1))
        XCTAssertEqual(top.minY, 50, accuracy: 1e-9)
        XCTAssertEqual(top.minX, 250, accuracy: 1e-9)
    }

    func testNormalized1000() {
        XCTAssertEqual(geo.globalPoint(normalized1000: CGPoint(x: 500, y: 500)), CGPoint(x: 400, y: 200))
        XCTAssertEqual(geo.globalPoint(normalized1000: CGPoint(x: 0, y: 1000)), CGPoint(x: 100, y: 350))
        // Out-of-range values are clamped to the window.
        XCTAssertEqual(geo.globalPoint(normalized1000: CGPoint(x: 1200, y: -5)), CGPoint(x: 700, y: 50))
        let r = geo.globalRect(normalized1000: 600, 400, 100, 200)   // corners given in any order
        XCTAssertEqual(r, CGRect(x: 160, y: 110, width: 300, height: 60))
    }

    func testPixelRoundTrip() {
        let p = CGPoint(x: 333, y: 123)
        XCTAssertEqual(geo.globalPoint(pixel: geo.pixel(global: p)), p)
        XCTAssertEqual(geo.globalPoint(pixel: CGPoint(x: 1200, y: 600)), CGPoint(x: 700, y: 350))
        XCTAssertEqual(geo.scaleX, 2)
    }
}

final class FuzzyMatchTests: XCTestCase {
    func testNormalize() {
        XCTAssertEqual(FuzzyMatch.normalize("  Wi-Fi…  Settings "), "wi fi settings")
        XCTAssertEqual(FuzzyMatch.normalize("Café"), "cafe")
    }

    func testScores() {
        XCTAssertEqual(FuzzyMatch.score(query: "Save", candidate: "save"), 1)
        XCTAssertGreaterThan(FuzzyMatch.score(query: "AdobeGCInfo", candidate: "AdobeGClnfo"), 0.9)   // OCR I/l
        XCTAssertGreaterThan(FuzzyMatch.score(query: "Max 9", candidate: "Max9"), 0.9)
        XCTAssertGreaterThan(FuzzyMatch.score(query: "Bluetooth", candidate: "Bluetooth settings"), 0.8)
        XCTAssertGreaterThan(FuzzyMatch.score(query: "Bluetooth", candidate: "Bluetoth"), 0.85)
        XCTAssertLessThan(FuzzyMatch.score(query: "Save", candidate: "Cancel"), 0.5)
        XCTAssertLessThan(FuzzyMatch.score(query: "General", candidate: "Network"), 0.6)
        XCTAssertEqual(FuzzyMatch.score(query: "", candidate: "x"), 0)
    }

    func testBestPrefersExact() {
        let items = ["Save As…", "Save", "Saved Items"]
        XCTAssertEqual(FuzzyMatch.best("save", in: items, label: { $0 })?.index, 1)
        XCTAssertNil(FuzzyMatch.best("Print", in: items, label: { $0 }))
    }
}

final class VisionParseTests: XCTestCase {
    func testSchemaReply() throws {
        let r = try VisionModelGrounder.parseReply(#"{"found": true, "box": [100, 200, 300, 400]}"#)
        XCTAssertTrue(r.found)
        XCTAssertEqual(r.box, [100, 200, 300, 400])
        XCTAssertEqual(r.point, CGPoint(x: 200, y: 300))
    }

    func testLenientForms() throws {
        let fenced = try VisionModelGrounder.parseReply("```json\n{\"bbox_2d\": [10, 20, 30, 40]}\n```")
        XCTAssertEqual(fenced.point, CGPoint(x: 20, y: 30))
        let pt = try VisionModelGrounder.parseReply(#"Here: {"x": 830, "y": 61}"#)
        XCTAssertEqual(pt.point, CGPoint(x: 830, y: 61))
        XCTAssertNil(pt.box)
        let frac = try VisionModelGrounder.parseReply(#"{"box": [0.1, 0.2, 0.3, 0.4]}"#)
        XCTAssertEqual(frac.point!.x, 200, accuracy: 1e-6)
        let arr = try VisionModelGrounder.parseReply(#"[{"bbox_2d": [0, 0, 100, 100], "label": "x"}]"#)
        XCTAssertEqual(arr.point, CGPoint(x: 50, y: 50))
    }

    func testNotFound() throws {
        XCTAssertFalse(try VisionModelGrounder.parseReply(#"{"found": false, "box": [0,0,0,0]}"#).found)
        XCTAssertFalse(try VisionModelGrounder.parseReply(#"{"found": true, "box": [0,0,0,0]}"#).found)
        XCTAssertThrowsError(try VisionModelGrounder.parseReply("I cannot see it"))
    }

    func testMapToScreen() throws {
        let geo = CaptureGeometry(windowFrame: CGRect(x: 296, y: 162, width: 920, height: 436),
                                  imageSize: CGSize(width: 1840, height: 872))
        let r = try VisionModelGrounder.parseReply(#"{"found": true, "box": [810, 20, 850, 100]}"#)
        let a = VisionModelGrounder.map(r, geometry: geo, label: "search")
        XCTAssertTrue(a.found)
        XCTAssertEqual(a.point!.x, 296 + 0.83 * 920, accuracy: 1e-6)
        XCTAssertEqual(a.point!.y, 162 + 0.06 * 436, accuracy: 1e-6)
        XCTAssertEqual(a.target?.origin, .vision)
        XCTAssertEqual(a.target?.ref, VisionModelGrounder.defaultRefBase)
        XCTAssertFalse(VisionModelGrounder.map(VisionReply(found: false), geometry: geo).found)
    }

    func testRequestBodyAndContent() throws {
        let body = VisionModelGrounder.requestBody(description: "the \"OK\" button", imageDataURI: "data:image/jpeg;base64,AAAA")
        let obj = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        XCTAssertEqual(obj["temperature"] as? Int, 0)
        let rf = obj["response_format"] as! [String: Any]
        XCTAssertEqual(rf["type"] as? String, "json_schema")
        let msgs = obj["messages"] as! [[String: Any]]
        let parts = msgs[1]["content"] as! [[String: Any]]
        XCTAssertEqual(parts[0]["type"] as? String, "image_url")
        XCTAssertTrue((parts[1]["text"] as! String).contains("\"OK\" button"))

        let reply = #"{"choices":[{"message":{"role":"assistant","content":"{\"found\":true,\"box\":[1,2,3,4]}"}}],"usage":{"prompt_tokens":812}}"#
        let (content, pt) = try VisionModelGrounder.extractContent(Data(reply.utf8))
        XCTAssertEqual(pt, 812)
        XCTAssertEqual(try VisionModelGrounder.parseReply(content).box, [1, 2, 3, 4])
    }

    func testJPEGDownscale() throws {
        let img = try XCTUnwrap(renderTextImage([("x", .zero)], size: CGSize(width: 2000, height: 1000)))
        let data = try XCTUnwrap(VisionModelGrounder.jpegData(img, maxSide: 1000))
        let src = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as! [String: Any]
        XCTAssertEqual(props[kCGImagePropertyPixelWidth as String] as? Int, 1000)
        XCTAssertEqual(props[kCGImagePropertyPixelHeight as String] as? Int, 500)
    }
}

/// Offline OCR on a rendered image with known text and positions.
final class SyntheticOCRTests: XCTestCase {
    // Window at (100, 50) points, 600x300 points, captured at 2x.
    let window = CGRect(x: 100, y: 50, width: 600, height: 300)
    let items: [(String, CGPoint)] = [("Save Changes", CGPoint(x: 60, y: 60)),
                                      ("Cancel", CGPoint(x: 700, y: 60)),
                                      ("Open Recent Documents", CGPoint(x: 60, y: 300)),
                                      ("Bluetooth", CGPoint(x: 700, y: 460))]

    func makeCapture() throws -> CapturedWindow {
        let img = try XCTUnwrap(renderTextImage(items, size: CGSize(width: 1200, height: 600), fontSize: 40))
        return CapturedWindow.fromImage(img, windowFrame: window, appName: "Synthetic", windowTitle: "Test")
    }

    /// Expected global rect of a rendered string (pixels / 2 + window origin).
    func expected(_ i: Int) -> CGRect {
        let r = renderedTextRect(items[i].0, at: items[i].1, fontSize: 40)
        return CGRect(x: window.minX + r.minX / 2, y: window.minY + r.minY / 2, width: r.width / 2, height: r.height / 2)
    }

    func testReadAndFind() async throws {
        let cap = try makeCapture()
        let src = OCRTargetSource(warmUp: true, capture: { cap })
        let snap = try await src.snapshot()
        XCTAssertEqual(snap.appName, "Synthetic")
        XCTAssertGreaterThanOrEqual(snap.targets.count, 4)
        XCTAssertTrue(snap.targets.allSatisfy { $0.role == "text" && $0.origin == .textRecognition && $0.ref >= 20000 })
        for (i, (text, _)) in items.enumerated() {
            let m = try await src.find(text: text.lowercased())
            let hit = try XCTUnwrap(m, "no match for \(text)")
            XCTAssertTrue(expected(i).insetBy(dx: -2, dy: -2).contains(hit.point),
                          "\(text): \(hit.point) not in \(expected(i))")
        }
        // Fuzzy: a misspelt query still lands on the line.
        let fuzzy = try await src.find(text: "Bluetoth")
        XCTAssertTrue(expected(3).insetBy(dx: -2, dy: -2).contains(try XCTUnwrap(fuzzy).point))
        // Unknown text: no match.
        let none = try await src.find(text: "Print Preview")
        XCTAssertNil(none)
    }

    func testSubstringNarrowsBox() async throws {
        let cap = try makeCapture()
        let src = OCRTargetSource(capture: { cap })
        _ = try await src.snapshot()
        let full = try XCTUnwrap(src.findInLast(text: "Open Recent Documents"))
        let part = try XCTUnwrap(src.findInLast(text: "Documents"))
        XCTAssertLessThan(part.target.frame.width, full.target.frame.width * 0.7)
        XCTAssertGreaterThan(part.point.x, full.point.x)   // "Documents" is the right end of the line
    }

    func testChainFallsBackFromAXToOCR() async throws {
        let cap = try makeCapture()
        let chain = GroundingChain(ocr: OCRTargetSource(capture: { cap }), vision: nil, capture: { cap })
        let ax = [Target(ref: 1, role: "Button", label: "Cancel", frame: CGRect(x: 10, y: 10, width: 40, height: 20))]
        let r1 = await chain.locate(text: "cancel", accessibility: ax)
        XCTAssertEqual(r1.tier, .accessibility)
        XCTAssertEqual(r1.point, CGPoint(x: 30, y: 20))
        XCTAssertEqual(r1.attempts.count, 1)

        let r2 = await chain.locate(text: "Save Changes", accessibility: ax)
        XCTAssertEqual(r2.tier, .ocr)
        XCTAssertTrue(expected(0).insetBy(dx: -2, dy: -2).contains(try XCTUnwrap(r2.point)))
        XCTAssertEqual(r2.attempts.map(\.tier), [.accessibility, .ocr])

        let r3 = await chain.locate(text: "Nothing like this", accessibility: ax)
        XCTAssertNil(r3.tier)
        XCTAssertFalse(r3.found)
    }
}

/// Needs the shared llama-server with the vision projector: VECTOR_LIVE=1.
final class LiveVisionTests: XCTestCase {
    func testVisionOnSyntheticImage() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VECTOR_LIVE"] == "1", "set VECTOR_LIVE=1")
        let g = VisionModelGrounder()
        let ok = await g.isAvailable()
        try XCTSkipUnless(ok, "vision server not up")
        let window = CGRect(x: 100, y: 50, width: 600, height: 300)
        let img = try XCTUnwrap(renderTextImage([("Save Changes", CGPoint(x: 60, y: 60)), ("Cancel", CGPoint(x: 700, y: 400))],
                                                size: CGSize(width: 1200, height: 600), fontSize: 40))
        let a = try await g.locate("the text \"Cancel\"", in: .fromImage(img, windowFrame: window))
        let r = renderedTextRect("Cancel", at: CGPoint(x: 700, y: 400), fontSize: 40)
        let truth = CGRect(x: 100 + r.minX / 2, y: 50 + r.minY / 2, width: r.width / 2, height: r.height / 2)
        XCTAssertTrue(a.found)
        XCTAssertTrue(truth.insetBy(dx: -10, dy: -10).contains(try XCTUnwrap(a.point)), "\(a.point!) vs \(truth) raw \(a.rawText)")
    }
}
