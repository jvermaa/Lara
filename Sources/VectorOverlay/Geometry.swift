import CoreGraphics

/// Coordinate conversion between the accessibility / Quartz global space (origin at the top-left of the
/// primary display, y down) and the AppKit global space (origin at the bottom-left of the primary display, y up).
/// Pure functions: the screen frames are passed in, so they are testable without a window server.
public enum OverlayGeometry {
    /// AX/global top-left rect -> AppKit global bottom-left rect. `primaryHeight` is the height of the
    /// primary display (the one whose AppKit frame origin is (0,0), i.e. `NSScreen.screens[0]`).
    public static func appKitRect(fromAX r: CGRect, primaryHeight: CGFloat) -> CGRect {
        let r = r.standardized
        return CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    /// AppKit global rect -> AX/global top-left rect (the inverse; the same formula).
    public static func axRect(fromAppKit r: CGRect, primaryHeight: CGFloat) -> CGRect {
        let r = r.standardized
        return CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    /// AX point -> AppKit point.
    public static func appKitPoint(fromAX p: CGPoint, primaryHeight: CGFloat) -> CGPoint {
        CGPoint(x: p.x, y: primaryHeight - p.y)
    }

    /// A global AppKit rect expressed in the coordinates of a window that covers `screenFrame` exactly.
    public static func localRect(_ appKit: CGRect, inScreen screenFrame: CGRect) -> CGRect {
        appKit.offsetBy(dx: -screenFrame.minX, dy: -screenFrame.minY)
    }

    /// Indexes of the screens (AppKit frames) a rect touches, in order of overlap area, largest first.
    public static func screens(touching appKit: CGRect, screens: [CGRect]) -> [Int] {
        let hits = screens.enumerated().compactMap { i, s -> (Int, CGFloat)? in
            let x = s.intersection(appKit)
            guard !x.isNull, x.width > 0 || x.height > 0 else { return nil }
            return (i, x.width * x.height)
        }
        return hits.sorted { $0.1 > $1.1 }.map(\.0)
    }

    /// Index of the screen that owns a rect: largest overlap, else the screen whose centre is nearest.
    public static func owningScreen(for appKit: CGRect, screens frames: [CGRect]) -> Int? {
        if let i = screens(touching: appKit, screens: frames).first { return i }
        guard !frames.isEmpty else { return nil }
        let c = CGPoint(x: appKit.midX, y: appKit.midY)
        return frames.indices.min { a, b in
            dist2(c, CGPoint(x: frames[a].midX, y: frames[a].midY)) < dist2(c, CGPoint(x: frames[b].midX, y: frames[b].midY))
        }
    }

    /// The bounding box of the ellipse drawn around a control: grows with the control so a long, thin
    /// button gets a visible oval rather than a hairline, and never smaller than `minSize`.
    public static func circleRect(around r: CGRect, padding: CGFloat = 10, minSize: CGFloat = 36) -> CGRect {
        let r = r.standardized
        // An ellipse inscribed in a box of size w*sqrt2 x h*sqrt2 passes through the rect's corners.
        // Each axis grows by at most 60 pt so a very large control does not get a huge oval.
        let w = max(min(r.width * 1.4142, r.width + 60) + padding, minSize)
        let h = max(min(r.height * 1.4142, r.height + 60) + padding, minSize)
        return CGRect(x: r.midX - w / 2, y: r.midY - h / 2, width: w, height: h)
    }

    /// The frame of the highlight drawn over a control (slightly larger than the control).
    public static func highlightRect(around r: CGRect, padding: CGFloat = 4) -> CGRect {
        r.standardized.insetBy(dx: -padding, dy: -padding)
    }

    /// Top-right placement of a HUD of `size` inside a screen's visible frame, `margin` from the edges.
    public static func hudOrigin(size: CGSize, visibleFrame v: CGRect, margin: CGFloat = 12) -> CGPoint {
        CGPoint(x: v.maxX - size.width - margin, y: v.maxY - size.height - margin)
    }

    private static func dist2(_ a: CGPoint, _ b: CGPoint) -> CGFloat { (a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y) }
}
