import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import VectorCore

/// The model's reply, in its own 0...1000 normalised image space.
public struct VisionReply: Equatable, Sendable {
    public var found: Bool
    /// [x1, y1, x2, y2] normalised 0...1000, if the model gave a box.
    public var box: [Double]?
    /// Click point normalised 0...1000 (box centre when a box was given).
    public var point: CGPoint?
}

/// Where the vision model says a described control is, mapped back to the screen.
public struct VisionAnswer: Sendable {
    public var found: Bool
    public var point: CGPoint?         // global screen points
    public var frame: CGRect?          // global screen points
    public var target: Target?         // role "visual", origin .vision, ref `refBase`
    public var rawText: String
    public var seconds: Double
    public var promptTokens: Int
}

/// Asks the shared llama-server (with the vision projector) to locate a described control in a screenshot.
/// Qwen3.6 VL answers in coordinates normalised to 0...1000 of the image (verified on recorded frames),
/// so the image's own pixel size does not matter for the mapping.
public final class VisionModelGrounder: @unchecked Sendable {
    public static let defaultRefBase = 30000
    public let endpoint: URL
    public let baseURL: URL
    public var maxImageSide: Int
    public var timeout: TimeInterval
    public var refBase: Int
    public var maxTokens = 48
    private let session: URLSession

    public init(config: VectorConfig = .fromEnvironment(), maxImageSide: Int = 1280, timeout: TimeInterval = 90,
                refBase: Int = VisionModelGrounder.defaultRefBase) {
        self.baseURL = config.baseURL
        self.endpoint = config.baseURL.appendingPathComponent("v1/chat/completions")
        self.maxImageSide = maxImageSide; self.timeout = timeout; self.refBase = refBase
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = timeout; c.timeoutIntervalForResource = timeout
        c.connectionProxyDictionary = [:]   // loopback only, never a proxy
        self.session = URLSession(configuration: c)
    }

    /// True when the server is up and reports vision support (GET /props).
    public func isAvailable() async -> Bool {
        let url = baseURL.appendingPathComponent("props")
        var req = URLRequest(url: url); req.timeoutInterval = 3
        guard let (data, _) = try? await session.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return ((obj["modalities"] as? [String: Any])?["vision"] as? Bool) == true
    }

    public func locate(_ description: String, in cap: CapturedWindow) async throws -> VisionAnswer {
        let t0 = CFAbsoluteTimeGetCurrent()
        guard let jpeg = Self.jpegData(cap.image, maxSide: maxImageSide) else {
            throw VectorError.other("could not encode screenshot")
        }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Self.requestBody(description: description,
                                        imageDataURI: "data:image/jpeg;base64," + jpeg.base64EncodedString(),
                                        maxTokens: maxTokens)
        let (data, resp) = try await session.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw VectorError.serverFailed("vision request HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1): "
                                           + String(decoding: data.prefix(300), as: UTF8.self))
        }
        let (content, promptTokens) = try Self.extractContent(data)
        let reply = try Self.parseReply(content)
        var ans = Self.map(reply, geometry: cap.geometry, refBase: refBase, label: description)
        ans.rawText = content
        ans.seconds = CFAbsoluteTimeGetCurrent() - t0
        ans.promptTokens = promptTokens
        return ans
    }

    // MARK: - Pure parts (unit-tested offline)

    public static let systemPrompt = """
    You locate controls in screenshots of a Mac app. Answer with JSON only. \
    Coordinates are normalised to 0-1000 across the image width (x) and height (y). \
    "box" is [x1, y1, x2, y2] around the control. If the control is not visible, answer {"found": false, "box": [0,0,0,0]}.
    """

    public static func userPrompt(_ description: String) -> String {
        "Find: \(description)\nGive the box of that control."
    }

    /// JSON schema the server turns into a grammar: the reply can only be this shape.
    public static let replySchema: [String: Any] = [
        "type": "object",
        "properties": [
            "found": ["type": "boolean"],
            "box": ["type": "array", "items": ["type": "integer", "minimum": 0, "maximum": 1000],
                    "minItems": 4, "maxItems": 4],
        ],
        "required": ["found", "box"],
    ]

    public static func requestBody(description: String, imageDataURI: String, maxTokens: Int = 48) -> Data {
        let body: [String: Any] = [
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": [
                    ["type": "image_url", "image_url": ["url": imageDataURI]],
                    ["type": "text", "text": userPrompt(description)],
                ]],
            ],
            "temperature": 0,
            "max_tokens": maxTokens,
            "cache_prompt": true,
            "response_format": ["type": "json_schema", "json_schema": ["name": "locate", "schema": replySchema]],
        ]
        return (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
    }

    /// Message content and prompt token count from an OpenAI-style chat completion.
    public static func extractContent(_ data: Data) throws -> (String, Int) {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let msg = choices.first?["message"] as? [String: Any],
              let content = msg["content"] as? String else {
            throw VectorError.badAction("vision reply without content: " + String(decoding: data.prefix(200), as: UTF8.self))
        }
        let pt = ((obj["usage"] as? [String: Any])?["prompt_tokens"] as? Int) ?? 0
        return (content, pt)
    }

    /// Lenient parse: tolerates code fences, surrounding text, "bbox_2d"/"bbox"/"box", or a bare "x"/"y" point,
    /// and 0...1 fractions (scaled to 0...1000).
    public static func parseReply(_ text: String) throws -> VisionReply {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let a = s.firstIndex(of: "{"), let b = s.lastIndex(of: "}"), a < b { s = String(s[a...b]) }
        else if let a = s.firstIndex(of: "["), let b = s.lastIndex(of: "]"), a < b { s = "{\"box\":" + s[a...b] + "}" }
        guard let data = s.data(using: .utf8),
              let any = try? JSONSerialization.jsonObject(with: data) else {
            throw VectorError.badAction("vision reply is not JSON: \(text.prefix(120))")
        }
        var obj: [String: Any]
        if let o = any as? [String: Any] { obj = o }
        else if let arr = any as? [[String: Any]], let first = arr.first { obj = first }
        else { throw VectorError.badAction("vision reply has no object: \(text.prefix(120))") }
        func num(_ v: Any?) -> Double? {
            if let d = v as? Double { return d }
            if let i = v as? Int { return Double(i) }
            if let n = v as? NSNumber { return n.doubleValue }
            if let s = v as? String { return Double(s) }
            return nil
        }
        let found = (obj["found"] as? Bool) ?? true
        var box: [Double]? = nil
        for key in ["box", "bbox_2d", "bbox"] {
            if let arr = obj[key] as? [Any] {
                let v = arr.compactMap(num)
                if v.count == 4 { box = v; break }
            }
        }
        var point: CGPoint? = nil
        if let p = obj["point"] as? [Any] ?? obj["point_2d"] as? [Any] {
            let v = p.compactMap(num); if v.count == 2 { point = CGPoint(x: v[0], y: v[1]) }
        }
        if point == nil, let x = num(obj["x"]), let y = num(obj["y"]) { point = CGPoint(x: x, y: y) }
        // Fractions instead of 0...1000.
        if let b = box, b.allSatisfy({ $0 >= 0 && $0 <= 1 }), b.contains(where: { $0 > 0 }) { box = b.map { $0 * 1000 } }
        if let p = point, p.x <= 1, p.y <= 1, p.x >= 0, p.y >= 0, p.x + p.y > 0 {
            point = CGPoint(x: p.x * 1000, y: p.y * 1000)
        }
        if let b = box, point == nil { point = CGPoint(x: (b[0] + b[2]) / 2, y: (b[1] + b[3]) / 2) }
        let degenerate = box.map { $0.allSatisfy { $0 == 0 } } ?? false
        let ok = found && !degenerate && point != nil
        return VisionReply(found: ok, box: ok ? box : nil, point: ok ? point : nil)
    }

    /// Model space to screen space.
    public static func map(_ r: VisionReply, geometry: CaptureGeometry, refBase: Int = defaultRefBase,
                           label: String = "") -> VisionAnswer {
        guard r.found, let p = r.point else {
            return VisionAnswer(found: false, point: nil, frame: nil, target: nil, rawText: "", seconds: 0, promptTokens: 0)
        }
        let gp = geometry.globalPoint(normalized1000: p)
        var frame: CGRect? = nil
        if let b = r.box { frame = geometry.globalRect(normalized1000: b[0], b[1], b[2], b[3]) }
        let f = frame ?? CGRect(x: gp.x - 4, y: gp.y - 4, width: 8, height: 8)
        let t = Target(ref: refBase, role: "visual", label: label, frame: f, origin: .vision)
        return VisionAnswer(found: true, point: gp, frame: frame, target: t, rawText: "", seconds: 0, promptTokens: 0)
    }

    /// Downscale so the longest side is at most `maxSide` pixels and encode as JPEG.
    public static func jpegData(_ image: CGImage, maxSide: Int, quality: Double = 0.85) -> Data? {
        var img = image
        let longest = max(image.width, image.height)
        if longest > maxSide {
            let s = Double(maxSide) / Double(longest)
            let w = max(1, Int(Double(image.width) * s)), h = max(1, Int(Double(image.height) * s))
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let scaled = ctx.makeImage() else { return nil }
            img = scaled
        }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}
