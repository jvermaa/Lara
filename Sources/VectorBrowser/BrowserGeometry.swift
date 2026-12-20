import Foundation
import AppKit
import ApplicationServices

/// Numbers the page reports about its window.
public struct BrowserViewMetrics: Codable, Equatable, Sendable {
    public var sx: Double, sy: Double       // window.screenX / screenY
    public var ow: Double, oh: Double       // outerWidth / outerHeight
    public var iw: Double, ih: Double       // innerWidth / innerHeight
    public var dpr: Double

    public init(sx: Double, sy: Double, ow: Double, oh: Double, iw: Double, ih: Double, dpr: Double = 2) {
        self.sx = sx; self.sy = sy; self.ow = ow; self.oh = oh; self.iw = iw; self.ih = ih; self.dpr = dpr
    }
}

/// Where the page's viewport sits on the screen, and how many screen points one CSS pixel covers.
public struct BrowserViewport: Equatable, Sendable {
    public enum Method: String, Sendable { case accessibilityWebArea, windowBounds, screenXY }
    public var origin: CGPoint
    public var scale: CGFloat
    public var method: Method

    public func globalFrame(forViewportRect r: CGRect) -> CGRect {
        CGRect(x: origin.x + r.minX * scale, y: origin.y + r.minY * scale, width: r.width * scale, height: r.height * scale)
    }
}

public enum BrowserGeometry {
    /// Best available estimate, in order of trust:
    /// 1. the accessibility web area frame (exact when found; scale = its width / innerWidth, which also covers page zoom),
    /// 2. the window bounds from the browser (left/top of window; toolbar = outerHeight - innerHeight),
    /// 3. window.screenX/screenY with the same toolbar maths.
    /// Toolbar maths assumes chrome only above the viewport (true unless Web Inspector is docked at the bottom or the
    /// Safari sidebar is open, which shifts x by the sidebar width; the AX route handles both).
    public static func viewport(metrics m: BrowserViewMetrics, webArea: CGRect?, windowBounds: CGRect?) -> BrowserViewport {
        if let w = webArea, w.width > 1, m.iw > 1 {
            return BrowserViewport(origin: w.origin, scale: w.width / CGFloat(m.iw), method: .accessibilityWebArea)
        }
        let toolbar = max(0, m.oh - m.ih)
        let side = max(0, (m.ow - m.iw) / 2)
        if let b = windowBounds {
            return BrowserViewport(origin: CGPoint(x: b.minX + side, y: b.minY + toolbar), scale: 1, method: .windowBounds)
        }
        return BrowserViewport(origin: CGPoint(x: m.sx + side, y: m.sy + toolbar), scale: 1, method: .screenXY)
    }
}

/// Finds the AXWebArea of the browser's front window (the page viewport in global screen coordinates).
public enum WebAreaProbe {
    /// `window` may be a known window frame to pick the right window when several are open; otherwise the focused one.
    public static func frame(bundleID: String, matchingWindow bounds: CGRect? = nil, maxNodes: Int = 1500, budget: TimeInterval = 1.0) -> CGRect? {
        let deadline = Date().addingTimeInterval(budget)
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first,
              AXIsProcessTrusted() else { return nil }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.4)
        var windows: [AXUIElement] = []
        if let bounds {
            var v: CFTypeRef?
            if AXUIElementCopyAttributeValue(ax, kAXWindowsAttribute as CFString, &v) == .success, let arr = v as? [AXUIElement] {
                windows = arr.filter { w in
                    guard let f = rect(of: w) else { return false }
                    return abs(f.minX - bounds.minX) < 3 && abs(f.minY - bounds.minY) < 3 && abs(f.width - bounds.width) < 3
                }
            }
        }
        if windows.isEmpty {
            var v: CFTypeRef?
            if AXUIElementCopyAttributeValue(ax, kAXFocusedWindowAttribute as CFString, &v) == .success, let w = v {
                windows = [w as! AXUIElement]
            }
        }
        guard let win = windows.first else { return nil }
        // breadth-first, capped
        var queue: [AXUIElement] = [win]
        var seen = 0
        var best: CGRect?
        while !queue.isEmpty, seen < maxNodes, Date() < deadline {
            let el = queue.removeFirst(); seen += 1
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &role)
            if (role as? String) == "AXWebArea" {
                if let f = rect(of: el), f.width > 1 {
                    if best == nil || f.width * f.height > best!.width * best!.height { best = f }
                }
                continue   // do not descend into the page
            }
            var kids: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &kids) == .success, let arr = kids as? [AXUIElement] {
                queue.append(contentsOf: arr)
            }
        }
        return best
    }

    static func rect(of el: AXUIElement) -> CGRect? {
        var pv: CFTypeRef?, sv: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &pv) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sv) == .success,
              let pv, let sv else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        guard AXValueGetValue(pv as! AXValue, .cgPoint, &p), AXValueGetValue(sv as! AXValue, .cgSize, &s) else { return nil }
        return CGRect(origin: p, size: s)
    }
}
