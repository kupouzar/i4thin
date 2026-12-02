// The icon: a thin "7" in the colours of iOS 7's own announcement, on white. Drawn here.
import AppKit
let out = URL(fileURLWithPath: CommandLine.arguments[1])
for (name, size) in [("Icon@2x.png", 120), ("Icon@3x.png", 180)] {
    let s = CGFloat(size)
    let c = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    c.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: s, height: s))
    if CommandLine.arguments.count > 2 {               // "Video": three sliders on blue
        let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [CGColor(red: 0.20, green: 0.67, blue: 0.95, alpha: 1), CGColor(red: 0.10, green: 0.30, blue: 0.85, alpha: 1)] as CFArray, locations: nil)!
        c.drawLinearGradient(g, start: CGPoint(x: 0, y: s), end: CGPoint(x: 0, y: 0), options: [])
        c.setStrokeColor(CGColor(gray: 1, alpha: 0.9)); c.setFillColor(CGColor(gray: 1, alpha: 1)); c.setLineWidth(0.045 * s); c.setLineCap(.round)
        for (y, x) in [(0.70, 0.36), (0.50, 0.64), (0.30, 0.44)] as [(CGFloat, CGFloat)] {
            c.move(to: CGPoint(x: 0.20 * s, y: y * s)); c.addLine(to: CGPoint(x: 0.80 * s, y: y * s)); c.strokePath()
            c.fillEllipse(in: CGRect(x: (x - 0.075) * s, y: (y - 0.075) * s, width: 0.15 * s, height: 0.15 * s))
        }
    } else {
    let seven = CGMutablePath()                      // origin bottom left
    seven.move(to: CGPoint(x: 0.30 * s, y: 0.77 * s))
    seven.addLine(to: CGPoint(x: 0.72 * s, y: 0.77 * s))
    seven.addLine(to: CGPoint(x: 0.42 * s, y: 0.20 * s))
    c.addPath(seven.copy(strokingWithWidth: 0.085 * s, lineCap: .round, lineJoin: .round, miterLimit: 4)); c.clip()
    let hex: [Int] = [0xFF3B30, 0xFF9500, 0xFFCC00, 0x4CD964, 0x34AADC, 0x5856D6]
    let colors = hex.map { CGColor(red: CGFloat($0 >> 16) / 255, green: CGFloat($0 >> 8 & 255) / 255, blue: CGFloat($0 & 255) / 255, alpha: 1) }
    let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: nil)!
    c.drawLinearGradient(g, start: CGPoint(x: 0.25 * s, y: 0.82 * s), end: CGPoint(x: 0.65 * s, y: 0.15 * s), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }
    let rep = NSBitmapImageRep(cgImage: c.makeImage()!)
    try! rep.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent(name))
}
