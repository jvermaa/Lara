// Draws Lara's icons: the app icon from the logo (Resources/LaraLogo.png), and menu-bar templates from code:
// the logo's hexagon mark.
//   swift scripts/make_icons.swift        (run from app/)
// Writes Resources/AppIcon.icns (16 to 1024 px, @1x and @2x), Resources/AppIcon-1024.png, and the menu-bar
// template images Resources/StatusIcon[@2x].png (the mark: ready) and Resources/StatusIconL[@2x].png (a smaller
// mark, lower-left: the app draws the phase symbol upper-right). Only CoreGraphics and iconutil.
import CoreGraphics
import Foundation
import ImageIO

let res = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources")
try FileManager.default.createDirectory(at: res, withIntermediateDirectories: true)

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: a)
}

func render(_ px: Int, to url: URL, _ draw: (CGContext) -> Void) {
    let c = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.interpolationQuality = .high
    draw(c)
    let d = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(d, c.makeImage()!, nil)
    guard CGImageDestinationFinalize(d) else { fatalError("could not write \(url.path)") }
}

// The glyph lives in an 18 x 18 unit box, y up (the menu-bar size in points): the logo's hexagon mark, a pointy-top
// hexagon with two parallel folds (top vertex to lower-left, upper-right to bottom) joined by a short bar.
func hexMark(center o: CGPoint, radius r: CGFloat, width w: CGFloat) -> CGPath {
    let v = (0..<6).map { i -> CGPoint in
        let a = CGFloat.pi / 2 - CGFloat(i) * CGFloat.pi / 3        // top, upper-right, lower-right, bottom, lower-left, upper-left
        return CGPoint(x: o.x + r * cos(a), y: o.y + r * sin(a))
    }
    func at(_ a: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint { CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t) }
    let p = CGMutablePath()
    p.addLines(between: v); p.closeSubpath()
    p.move(to: v[0]); p.addLine(to: v[4])
    p.move(to: v[1]); p.addLine(to: v[3])
    p.move(to: at(v[0], v[4], 0.45)); p.addLine(to: at(v[1], v[3], 0.52))
    return p.copy(strokingWithWidth: w, lineCap: .round, lineJoin: .round, miterLimit: 4)
}

// App icon: the Lara logo (Resources/LaraLogo.png, 1024 px) on the macOS grid: 1024 canvas, 824 body inset 100,
// corner 185.4, drop shadow below. The logo's 780 px square at (120, 150) from its top-left fills the body.
let logo: CGImage = {
    let url = res.appendingPathComponent("LaraLogo.png")
    guard let s = CGImageSourceCreateWithURL(url as CFURL, nil), let i = CGImageSourceCreateImageAtIndex(s, 0, nil)
    else { fatalError("missing \(url.path)") }
    return i
}()
func appIcon(_ c: CGContext, _ px: Int) {
    let k = CGFloat(px) / 1024
    c.scaleBy(x: k, y: k)
    let body = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerWidth: 185.4, cornerHeight: 185.4, transform: nil)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: rgb(0, 0.3))
    c.addPath(body); c.setFillColor(rgb(0xF3D5CF)); c.fillPath()
    c.restoreGState()
    c.saveGState()
    c.addPath(body); c.clip()
    let s: CGFloat = 824 / 780
    c.draw(logo, in: CGRect(x: 100 - 120 * s, y: 100 - (1024 - 930) * s, width: 1024 * s, height: 1024 * s))
    c.restoreGState()
}

// Menu-bar template: black with alpha (macOS tints it for light, dark and highlighted menu bars). Full: the mark
// fills the box (ready). Small: the mark sits lower-left, leaving the upper-right for the app's phase symbol.
func template(_ c: CGContext, _ px: Int, full: Bool) {
    c.scaleBy(x: CGFloat(px) / 18, y: CGFloat(px) / 18)
    c.setFillColor(rgb(0))
    c.addPath(full ? hexMark(center: CGPoint(x: 9, y: 9), radius: 8, width: 1.55)
                   : hexMark(center: CGPoint(x: 5.9, y: 6.3), radius: 5, width: 1.35))
    c.fillPath()
}

let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for pt in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = scale == 1 ? "icon_\(pt)x\(pt).png" : "icon_\(pt)x\(pt)@2x.png"
        render(pt * scale, to: iconset.appendingPathComponent(name)) { appIcon($0, pt * scale) }
    }
}
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", res.appendingPathComponent("AppIcon.icns").path]
try iconutil.run(); iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else { fatalError("iconutil failed") }
try? FileManager.default.removeItem(at: iconset)

render(1024, to: res.appendingPathComponent("AppIcon-1024.png")) { appIcon($0, 1024) }
for (name, full) in [("StatusIcon", true), ("StatusIconL", false)] {
    render(18, to: res.appendingPathComponent("\(name).png")) { template($0, 18, full: full) }
    render(36, to: res.appendingPathComponent("\(name)@2x.png")) { template($0, 36, full: full) }
}
print("wrote \(res.path): AppIcon.icns, AppIcon-1024.png, StatusIcon[@2x].png, StatusIconL[@2x].png")
