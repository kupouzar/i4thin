// Draws the V Store icon: swift icon.swift icon.png
import AppKit
let n = 180.0
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let c = CGContext(data: nil, width: Int(n), height: Int(n), bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
func colour(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor { CGColor(colorSpace: space, components: [r, g, b, a])! }
// full square: iOS rounds the corners itself
let blue = CGGradient(colorsSpace: space, colors: [colour(0.30, 0.78, 1.0), colour(0.04, 0.35, 0.92)] as CFArray, locations: [0, 1])!
c.drawLinearGradient(blue, start: CGPoint(x: 40, y: n), end: CGPoint(x: 140, y: 0), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
// soft light from above
let glow = CGGradient(colorsSpace: space, colors: [colour(1, 1, 1, 0.28), colour(1, 1, 1, 0)] as CFArray, locations: [0, 1])!
c.drawRadialGradient(glow, startCenter: CGPoint(x: 55, y: 165), startRadius: 0, endCenter: CGPoint(x: 55, y: 165), endRadius: 130, options: [])
// a V of two glassy strokes
c.setLineCap(.round); c.setLineWidth(27)
c.setShadow(offset: CGSize(width: 0, height: -4), blur: 10, color: colour(0, 0.1, 0.35, 0.35))
func stroke(_ from: CGPoint, _ to: CGPoint, _ alpha: Double) { c.setStrokeColor(colour(1, 1, 1, alpha)); c.move(to: from); c.addLine(to: to); c.strokePath() }
stroke(CGPoint(x: 134, y: 132), CGPoint(x: 90, y: 47), 0.78)
stroke(CGPoint(x: 46, y: 132), CGPoint(x: 90, y: 47), 1.0)
let rep = NSBitmapImageRep(cgImage: c.makeImage()!)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
