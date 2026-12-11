// Draws the app icon in every size an iPad (iOS 10) needs.
// Usage: xcrun swift make_icon.swift <dir> — writes the PNGs straight into the bundle.
import CoreGraphics
import Foundation
import ImageIO

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

func linear(_ ctx: CGContext, _ colors: [CGColor], from: CGPoint, to: CGPoint) {
    let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: nil)!
    ctx.drawLinearGradient(g, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

/// Draws in 1024×1024 coordinates with the origin at the top left.
func draw(_ ctx: CGContext) {
    // background
    linear(ctx, [rgb(0x1E1B4B), rgb(0x1D4ED8)], from: CGPoint(x: 0, y: 0), to: CGPoint(x: 1024, y: 1024))

    // background: a computer monitor (outline + stand)
    let mon = CGRect(x: 120, y: 210, width: 600, height: 400)
    ctx.setStrokeColor(rgb(0xFFFFFF, 0.38))
    ctx.setLineWidth(30)
    ctx.addPath(CGPath(roundedRect: mon, cornerWidth: 44, cornerHeight: 44, transform: nil))
    ctx.strokePath()
    ctx.setFillColor(rgb(0xFFFFFF, 0.38))
    ctx.fill(CGRect(x: 395, y: 625, width: 50, height: 70))
    ctx.addPath(CGPath(roundedRect: CGRect(x: 300, y: 690, width: 240, height: 30), cornerWidth: 15, cornerHeight: 15, transform: nil))
    ctx.fillPath()

    // foreground: a landscape iPad with a shadow
    let pad = CGRect(x: 390, y: 400, width: 520, height: 400)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: 24), blur: 60, color: rgb(0x000000, 0.45))
    ctx.setFillColor(rgb(0xF8FAFC))
    ctx.addPath(CGPath(roundedRect: pad, cornerWidth: 56, cornerHeight: 56, transform: nil))
    ctx.fillPath()
    ctx.restoreGState()

    // iPad screen — the same image as the monitor: it extends it
    let screen = pad.insetBy(dx: 34, dy: 34)
    ctx.saveGState()
    ctx.addPath(CGPath(roundedRect: screen, cornerWidth: 22, cornerHeight: 22, transform: nil))
    ctx.clip()
    linear(ctx, [rgb(0x22D3EE), rgb(0x6366F1)], from: CGPoint(x: screen.minX, y: screen.minY),
           to: CGPoint(x: screen.maxX, y: screen.maxY))
    ctx.restoreGState()

    // touch: a ring under the cursor tip
    let tip = CGPoint(x: 610, y: 545)
    ctx.setStrokeColor(rgb(0xFFFFFF, 0.85))
    ctx.setLineWidth(12)
    ctx.strokeEllipse(in: CGRect(x: tip.x - 58, y: tip.y - 58, width: 116, height: 116))
    ctx.setFillColor(rgb(0xFFFFFF, 0.22))
    ctx.fillEllipse(in: CGRect(x: tip.x - 58, y: tip.y - 58, width: 116, height: 116))

    // arrow cursor
    let arrow: [CGPoint] = [(0, 0), (0, 17), (4, 13.2), (6.8, 19.6), (9.6, 18.4), (6.9, 12.2), (12, 12)]
        .map { CGPoint(x: tip.x + $0.0 * 11, y: tip.y + $0.1 * 11) }
    let path = CGMutablePath()
    path.addLines(between: arrow)
    path.closeSubpath()
    ctx.addPath(path)
    ctx.setFillColor(rgb(0xFFFFFF))
    ctx.setStrokeColor(rgb(0x0F172A))
    ctx.setLineWidth(9)
    ctx.setLineJoin(.round)
    ctx.drawPath(using: .fillStroke)
}

func render(size: Int, to url: URL) {
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.interpolationQuality = .high
    let s = CGFloat(size) / 1024
    ctx.translateBy(x: 0, y: CGFloat(size))
    ctx.scaleBy(x: s, y: -s)
    draw(ctx)
    let dst = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dst, ctx.makeImage()!, nil)
    CGImageDestinationFinalize(dst)
}

let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
// names match what Xcode emits for iPad without an asset catalog; Info.plist uses CFBundleIcons~ipad
let sizes: [(String, Int)] = [
    ("AppIcon29x29~ipad", 29), ("AppIcon29x29@2x~ipad", 58),
    ("AppIcon40x40~ipad", 40), ("AppIcon40x40@2x~ipad", 80),
    ("AppIcon76x76~ipad", 76), ("AppIcon76x76@2x~ipad", 152),
]
for (name, px) in sizes { render(size: px, to: out.appendingPathComponent(name + ".png")) }
if CommandLine.arguments.count > 2 { render(size: 1024, to: URL(fileURLWithPath: CommandLine.arguments[2])) }
