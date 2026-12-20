import Foundation
import CoreGraphics

/// How a captured window image maps onto global screen coordinates (points, top-left origin).
public struct CaptureGeometry: Equatable, Sendable {
    /// The captured window's frame in global screen points (top-left origin).
    public var windowFrame: CGRect
    /// The image size in pixels (usually windowFrame.size * backing scale).
    public var imageSize: CGSize

    public init(windowFrame: CGRect, imageSize: CGSize) {
        self.windowFrame = windowFrame; self.imageSize = imageSize
    }

    /// Pixels per point along each axis.
    public var scaleX: CGFloat { windowFrame.width > 0 ? imageSize.width / windowFrame.width : 1 }
    public var scaleY: CGFloat { windowFrame.height > 0 ? imageSize.height / windowFrame.height : 1 }

    /// Vision bounding box (normalised 0...1, bottom-left origin) to a global screen rect.
    public func globalRect(visionNormalized r: CGRect) -> CGRect {
        let w = windowFrame.width, h = windowFrame.height
        return CGRect(x: windowFrame.minX + r.minX * w,
                      y: windowFrame.minY + (1 - r.maxY) * h,
                      width: r.width * w, height: r.height * h)
    }

    /// Image pixel (top-left origin) to a global screen point.
    public func globalPoint(pixel p: CGPoint) -> CGPoint {
        CGPoint(x: windowFrame.minX + p.x / scaleX, y: windowFrame.minY + p.y / scaleY)
    }

    /// Global screen point to image pixel (top-left origin).
    public func pixel(global p: CGPoint) -> CGPoint {
        CGPoint(x: (p.x - windowFrame.minX) * scaleX, y: (p.y - windowFrame.minY) * scaleY)
    }

    /// Point normalised to 0...1000 across the image (the Qwen-VL convention) to a global screen point.
    public func globalPoint(normalized1000 p: CGPoint) -> CGPoint {
        CGPoint(x: windowFrame.minX + clamp1000(p.x) / 1000 * windowFrame.width,
                y: windowFrame.minY + clamp1000(p.y) / 1000 * windowFrame.height)
    }

    /// Box [x1, y1, x2, y2] normalised to 0...1000 to a global screen rect.
    public func globalRect(normalized1000 x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat) -> CGRect {
        let a = globalPoint(normalized1000: CGPoint(x: min(x1, x2), y: min(y1, y2)))
        let b = globalPoint(normalized1000: CGPoint(x: max(x1, x2), y: max(y1, y2)))
        return CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
    }

    private func clamp1000(_ v: CGFloat) -> CGFloat { min(max(v, 0), 1000) }
}

/// Where a click on this box lands (its centre).
public func clickPoint(_ r: CGRect) -> CGPoint { CGPoint(x: r.midX, y: r.midY) }
