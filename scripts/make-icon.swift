// Run from the repository root with swift scripts/make-icon.swift.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let space = CGColorSpace(name: CGColorSpace.sRGB)!
let resources = URL(fileURLWithPath: "Packaging", isDirectory: true)
func color(_ hex: Int, alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha)
}
func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

// The B's spine ends in the fork of a bookmark. The two counters stay open at small sizes.
func ribbon() -> CGPath {
    let p = CGMutablePath()
    p.move(to: point(32, 24)); p.addLine(to: point(65, 24))
    p.addCurve(to: point(79, 57), control1: point(88, 24), control2: point(95, 45))
    p.addCurve(to: point(67, 92), control1: point(101, 64), control2: point(91, 92))
    p.addLine(to: point(55, 92)); p.addLine(to: point(45, 84)); p.addLine(to: point(32, 98)); p.closeSubpath()
    p.move(to: point(48, 38)); p.addLine(to: point(63, 38))
    p.addCurve(to: point(63, 52), control1: point(76, 38), control2: point(76, 52))
    p.addLine(to: point(48, 52)); p.closeSubpath()
    p.move(to: point(48, 65)); p.addLine(to: point(65, 65))
    p.addCurve(to: point(65, 78), control1: point(79, 65), control2: point(79, 78))
    p.addLine(to: point(48, 78)); p.closeSubpath()
    return p
}
func gradient(_ ctx: CGContext, _ colors: [CGColor], from: CGPoint, to: CGPoint) {
    let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!
    ctx.drawLinearGradient(gradient, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}
func render(_ pixels: Int) throws -> Data {
    let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let grid = CGFloat(pixels) / 1024
    ctx.translateBy(x: 100 * grid, y: CGFloat(pixels) - 100 * grid)
    ctx.scaleBy(x: 824 * grid / 120, y: -824 * grid / 120)
    let tile = CGPath(roundedRect: CGRect(x: 0, y: 0, width: 120, height: 120), cornerWidth: 27, cornerHeight: 27, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -2 * grid), blur: 8 * grid, color: color(0x062923, alpha: 0.3))
    ctx.addPath(tile); ctx.setFillColor(color(0x164A48)); ctx.fillPath(); ctx.restoreGState()
    ctx.saveGState(); ctx.addPath(tile); ctx.clip()
    gradient(ctx, [color(0x317F77), color(0x165554), color(0x103B42)], from: point(4, 0), to: point(108, 125))
    ctx.addPath(tile); ctx.setStrokeColor(color(0xBAE9D9, alpha: 0.28)); ctx.setLineWidth(0.7); ctx.strokePath()
    ctx.restoreGState()

    // The end of the ribbon curls behind the front face.
    let fold = CGMutablePath()
    fold.move(to: point(24, 43)); fold.addLine(to: point(27, 31))
    fold.addQuadCurve(to: point(37, 24), control: point(29, 24))
    fold.addLine(to: point(44, 24)); fold.addLine(to: point(40, 43)); fold.closeSubpath()
    ctx.saveGState(); ctx.addPath(fold); ctx.clip()
    gradient(ctx, [color(0xFFC073), color(0xD47B45)], from: point(24, 32), to: point(41, 40)); ctx.restoreGState()
    let mark = ribbon()
    ctx.saveGState(); ctx.setShadow(offset: CGSize(width: 0, height: -2 * grid), blur: 5 * grid, color: color(0x092E31, alpha: 0.5))
    ctx.addPath(mark); ctx.setFillColor(color(0xFFF0D7)); ctx.fillPath(using: .evenOdd); ctx.restoreGState()
    ctx.addPath(mark); ctx.clip(using: .evenOdd)
    gradient(ctx, [color(0xFFF9E7), color(0xF2DEC0)], from: point(35, 24), to: point(82, 96))
    let data = NSMutableData()
    let out = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(out, ctx.makeImage()!, nil)
    guard CGImageDestinationFinalize(out) else { throw CocoaError(.fileWriteUnknown) }
    return data as Data
}

let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
let set = temporary.appendingPathComponent("Bookmarker.iconset")
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: temporary) }
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let png = try render(size * scale)
        let suffix = scale == 1 ? "" : "@2x"
        try png.write(to: set.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
        if size * scale == 1024 { try png.write(to: resources.appendingPathComponent("Bookmarker.png")) }
    }
}
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", set.path, "-o", resources.appendingPathComponent("Bookmarker.icns").path]
try iconutil.run(); iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }

// A vector template lets macOS supply the correct menu bar color at either display scale.
var box = CGRect(x: 0, y: 0, width: 18, height: 18)
let pdf = CGContext(resources.appendingPathComponent("BookmarkerMenu.pdf") as CFURL, mediaBox: &box, nil)!
pdf.beginPDFPage(nil); pdf.translateBy(x: 9, y: 9); pdf.scaleBy(x: 0.21, y: -0.21); pdf.translateBy(x: -60, y: -61)
pdf.addPath(ribbon()); pdf.setFillColor(color(0x000000)); pdf.fillPath(using: .evenOdd)
pdf.endPDFPage(); pdf.closePDF()
