// SPDX-License-Identifier: LicenseRef-MITNC-1.0
// Renders the MacFrame app icon (all macOS iconset sizes) with CoreGraphics.
// usage: swift tools/make-icon/make_icon.swift <out.iconset> [preview.png]
//        iconutil -c icns <out.iconset> -o app/Resources/AppIcon.icns

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

func color(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

func roundedRect(_ r: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func roundedTriangle(_ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint, radius: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let mid12 = CGPoint(x: (p1.x + p2.x) * 0.5, y: (p1.y + p2.y) * 0.5)
    path.move(to: mid12)
    path.addArc(tangent1End: p2, tangent2End: p3, radius: radius)
    path.addArc(tangent1End: p3, tangent2End: p1, radius: radius)
    path.addArc(tangent1End: p1, tangent2End: p2, radius: radius)
    path.closeSubpath()
    return path
}

func render(size px: Int) -> CGImage {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let s = CGFloat(px) / 1024.0
    ctx.scaleBy(x: s, y: s)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // Solid deep cobalt-indigo brand color (pure flat fill, no gradient)
    let bgHex: UInt32 = 0x224FD1

    // macOS icon grid: 824×824 body centred in a 1024 canvas
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let bodyPath = roundedRect(body, 185)

    // Subtle standard macOS icon grid drop shadow + pure solid fill
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: color(0x000000, 0.28))
    ctx.addPath(bodyPath)
    ctx.setFillColor(color(bgHex))
    ctx.fillPath()
    ctx.restoreGState()

    // Minimalist dual overlapping video frames (flat geometric echo: previous -> current)
    // Slightly shifted down-left for optical balance given the higher visual weight of the solid white front frame
    let fw: CGFloat = 440
    let fh: CGFloat = 318
    let fr: CGFloat = 64
    let backCenter = CGPoint(x: 438, y: 452)
    let frontCenter = CGPoint(x: 558, y: 552)
    func frameRect(_ c: CGPoint) -> CGRect {
        CGRect(x: c.x - fw * 0.5, y: c.y - fh * 0.5, width: fw, height: fh)
    }

    // Back frame: flat translucent white (no stroke, no dashes)
    let backRect = frameRect(backCenter)
    ctx.addPath(roundedRect(backRect, fr))
    ctx.setFillColor(color(0xFFFFFF, 0.35))
    ctx.fillPath()

    // Front frame: crisp pure white (flat, no inner shadow)
    let frontRect = frameRect(frontCenter)
    ctx.addPath(roundedRect(frontRect, fr))
    ctx.setFillColor(color(0xFFFFFF, 1.0))
    ctx.fillPath()

    // Optically centered rounded play triangle in matching solid background color
    let tc = CGPoint(x: frontRect.midX + 14, y: frontRect.midY)
    let triTop = CGPoint(x: tc.x - 56, y: tc.y + 74)
    let triTip = CGPoint(x: tc.x + 72, y: tc.y)
    let triBot = CGPoint(x: tc.x - 56, y: tc.y - 74)
    let tri = roundedTriangle(triTop, triTip, triBot, radius: 18)
    ctx.addPath(tri)
    ctx.setFillColor(color(bgHex))
    ctx.fillPath()

    return ctx.makeImage()!
}

func writePNG(_ img: CGImage, _ path: String) {
    let url = URL(fileURLWithPath: path) as CFURL
    let dst = CGImageDestinationCreateWithURL(url, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dst, img, nil)
    CGImageDestinationFinalize(dst)
}

let args = CommandLine.arguments
guard args.count >= 2 else {
    print("usage: make_icon.swift <out.iconset> [preview.png]")
    exit(2)
}
let outDir = args[1]
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
let specs: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
]
for (name, px) in specs {
    writePNG(render(size: px), outDir + "/" + name)
}
if args.count >= 3 {
    writePNG(render(size: 1024), args[2])
}
print("Wrote iconset to \(outDir)")
