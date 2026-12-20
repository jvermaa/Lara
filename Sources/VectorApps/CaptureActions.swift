import Foundation
import AVFoundation
import ImageIO
import VectorCore

/// screenshot and screen_record via `/usr/sbin/screencapture` (silent). Files go under app/tmp/captures by default.
public final class CaptureActions: ActionExecutor {
    public var directory: URL
    public var maxSeconds: Int

    public init(directory: URL? = nil, config: VectorConfig = .fromEnvironment(), maxSeconds: Int = 120) {
        self.directory = directory ?? config.tempDirectory.appendingPathComponent("captures")
        self.maxSeconds = maxSeconds
    }

    public func canExecute(_ action: Action) -> Bool {
        switch action {
        case .screenshot, .screenRecord: return true
        default: return false
        }
    }

    public func execute(_ action: Action, screen: ScreenSnapshot?) async -> ActionResult {
        let clock = Clock()
        do {
            switch action {
            case .screenshot(let p): return try screenshot(action, p, clock)
            case .screenRecord(let s, let p): return try await record(action, s, p, clock)
            default: return clock.result(action, ok: false, "CaptureActions cannot run \(action.name)")
            }
        } catch {
            return clock.result(action, ok: false, "Capture: \(error)")
        }
    }

    static func stamp(_ d: Date = Date()) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return f.string(from: d)
    }

    /// Resolve the output path: nil -> directory/<prefix>-<stamp>.<ext>; relative -> under `directory`;
    /// a missing or different extension gets `ext` appended.
    public func outputURL(_ path: String?, prefix: String, ext: String, now: Date = Date()) -> URL {
        var url: URL
        if let p = path?.trimmingCharacters(in: .whitespaces), !p.isEmpty {
            let e = (p as NSString).expandingTildeInPath
            url = e.hasPrefix("/") ? URL(fileURLWithPath: e) : directory.appendingPathComponent(e)
            if url.hasDirectoryPath { url = url.appendingPathComponent("\(prefix)-\(Self.stamp(now)).\(ext)") }
        } else {
            url = directory.appendingPathComponent("\(prefix)-\(Self.stamp(now)).\(ext)")
        }
        if url.pathExtension.lowercased() != ext { url = url.appendingPathExtension(ext) }
        return url
    }

    func screenshot(_ a: Action, _ path: String?, _ clock: Clock) throws -> ActionResult {
        let url = outputURL(path, prefix: "screenshot", ext: "png")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let o = try ScriptRunner.runProcess("/usr/sbin/screencapture", ["-x", "-t", "png", url.path], timeout: 20)
        guard o.status == 0, let size = Self.imageSize(url) else {
            return clock.result(a, ok: false, "Screenshot failed (\(o.status)) \(o.stderr): needs Screen Recording permission.")
        }
        return clock.result(a, ok: true, "Screenshot saved to \(url.path) (\(Int(size.width))x\(Int(size.height))).",
                            spoken: "Screenshot saved.", artifact: url.path)
    }

    public static func imageSize(_ url: URL) -> CGSize? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return CGSize(width: w, height: h)
    }

    public static func movieDuration(_ url: URL) async -> Double? {
        let asset = AVURLAsset(url: url)
        guard let d = try? await asset.load(.duration), d.isNumeric else { return nil }
        return d.seconds
    }

    func record(_ a: Action, _ seconds: Int, _ path: String?, _ clock: Clock) async throws -> ActionResult {
        let n = max(1, min(maxSeconds, seconds))
        let url = outputURL(path, prefix: "recording", ext: "mov")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let o = try await Task.detached {
            try ScriptRunner.runProcess("/usr/sbin/screencapture", ["-x", "-v", "-V", String(n), url.path], timeout: Double(n) + 30)
        }.value
        guard o.status == 0, FileManager.default.fileExists(atPath: url.path) else {
            return clock.result(a, ok: false, "Recording failed (\(o.status)) \(o.stderr): needs Screen Recording permission.")
        }
        let dur = await Self.movieDuration(url) ?? 0
        let ok = dur >= Double(n) - 1.0
        return clock.result(a, ok: ok, String(format: "Recorded %d s of the screen to %@ (movie is %.1f s).", n, url.path, dur),
                            spoken: ok ? "Recording saved." : nil, artifact: url.path)
    }
}
