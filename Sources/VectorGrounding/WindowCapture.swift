import Foundation
import AppKit
import CoreGraphics
import ScreenCaptureKit
import VectorCore

/// A captured window image plus what is needed to map it back to the screen.
public struct CapturedWindow: @unchecked Sendable {
    public var image: CGImage
    public var geometry: CaptureGeometry
    public var appName: String
    public var bundleID: String?
    public var pid: Int32?
    public var windowTitle: String
    public var captureSeconds: Double

    public init(image: CGImage, geometry: CaptureGeometry, appName: String = "", bundleID: String? = nil,
                pid: Int32? = nil, windowTitle: String = "", captureSeconds: Double = 0) {
        self.image = image; self.geometry = geometry; self.appName = appName; self.bundleID = bundleID
        self.pid = pid; self.windowTitle = windowTitle; self.captureSeconds = captureSeconds
    }

    /// Wrap an image already on disk (e.g. a recorded frame) whose window frame is known.
    public static func fromImage(_ image: CGImage, windowFrame: CGRect, appName: String = "",
                                 windowTitle: String = "") -> CapturedWindow {
        CapturedWindow(image: image, geometry: CaptureGeometry(windowFrame: windowFrame,
                       imageSize: CGSize(width: image.width, height: image.height)),
                       appName: appName, windowTitle: windowTitle)
    }
}

/// Captures the frontmost app's frontmost normal window with ScreenCaptureKit
/// (same approach as tools/perceive: desktop-independent window filter at the backing scale).
public enum WindowCapture {
    public static func frontmostWindow(pid explicitPID: Int32? = nil) async throws -> CapturedWindow {
        let t0 = CFAbsoluteTimeGetCurrent()
        let app = explicitPID.flatMap { NSRunningApplication(processIdentifier: $0) }
            ?? NSWorkspace.shared.frontmostApplication
        guard let app else { throw VectorError.other("no frontmost application") }
        let pid = app.processIdentifier
        let content: SCShareableContent
        do { content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
        catch { throw VectorError.permission("Screen Recording (\(error.localizedDescription))") }
        let wins = content.windows.filter {
            $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.frame.width > 50 && $0.frame.height > 50
        }
        // Front-to-back order from the window server picks the window the user is looking at.
        let order = frontToBackWindowIDs(pid: pid)
        let chosen = order.lazy.compactMap { id in wins.first { $0.windowID == id } }.first
            ?? wins.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        guard let w = chosen else { throw VectorError.other("no on-screen window for \(app.localizedName ?? "app")") }
        let filter = SCContentFilter(desktopIndependentWindow: w)
        let scale = CGFloat(filter.pointPixelScale)
        let config = SCStreamConfiguration()
        config.width = Int(w.frame.width * scale); config.height = Int(w.frame.height * scale)
        config.showsCursor = false
        let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return CapturedWindow(image: img,
                              geometry: CaptureGeometry(windowFrame: w.frame,
                                                        imageSize: CGSize(width: img.width, height: img.height)),
                              appName: app.localizedName ?? "", bundleID: app.bundleIdentifier, pid: pid,
                              windowTitle: w.title ?? "", captureSeconds: CFAbsoluteTimeGetCurrent() - t0)
    }

    static func frontToBackWindowIDs(pid: Int32) -> [CGWindowID] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        return info.compactMap { d in
            guard (d[kCGWindowOwnerPID as String] as? Int32) == pid, (d[kCGWindowLayer as String] as? Int) == 0,
                  let n = d[kCGWindowNumber as String] as? Int else { return nil }
            return CGWindowID(n)
        }
    }
}
