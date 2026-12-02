// Draws the app icon (square artwork; iOS applies its own mask): layered glass "i4".
import AppKit
let S: CGFloat = 1024
let space = CGColorSpace(name: CGColorSpace.sRGB)!
func ctx(_ n: Int) -> CGContext { CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)! }
func c(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor { CGColor(colorSpace: space, components: [r/255, g/255, b/255, a])! }
func linear(_ x: CGContext, _ colors: [CGColor], _ from: CGPoint, _ to: CGPoint) {
    x.drawLinearGradient(CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}
let x = ctx(Int(S))
// Back layer: deep blue with two soft discs, as in the iOS 26 wallpaper.
linear(x, [c(10,38,120), c(20,110,235), c(95,205,250)], CGPoint(x: S, y: 0), CGPoint(x: 0, y: S))
func disc(_ cx: CGFloat, _ cy: CGFloat, _ r: CGFloat, _ a: CGColor, _ b: CGColor) {
    x.saveGState(); x.addEllipse(in: CGRect(x: cx-r, y: cy-r, width: 2*r, height: 2*r)); x.clip()
    linear(x, [a, b], CGPoint(x: cx-r, y: cy+r), CGPoint(x: cx+r, y: cy-r)); x.restoreGState()
    x.setStrokeColor(c(255,255,255,0.30)); x.setLineWidth(5); x.strokeEllipse(in: CGRect(x: cx-r, y: cy-r, width: 2*r, height: 2*r))
}
disc(120, 160, 520, c(150,245,225,0.75), c(20,160,200,0.25))
disc(930, 890, 430, c(140,120,255,0.65), c(30,40,160,0.15))
// The letters as one path: "i4" in SF Rounded.
let font: NSFont = { let f = NSFont.systemFont(ofSize: 600, weight: .heavy); return NSFont(descriptor: f.fontDescriptor.withDesign(.rounded)!, size: 600)! }()
let line = CTLineCreateWithAttributedString(NSAttributedString(string: "i4", attributes: [.font: font, .kern: 6]))
let glyphs = CGMutablePath()
for run in CTLineGetGlyphRuns(line) as! [CTRun] {
    let f = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName as String] as! CTFont
    for i in 0..<CTRunGetGlyphCount(run) {
        var g = CGGlyph(), p = CGPoint()
        CTRunGetGlyphs(run, CFRange(location: i, length: 1), &g); CTRunGetPositions(run, CFRange(location: i, length: 1), &p)
        if let path = CTFontCreatePathForGlyph(f, g, nil) { glyphs.addPath(path, transform: CGAffineTransform(translationX: p.x, y: p.y)) }
    }
}
let box = glyphs.boundingBoxOfPath
var move = CGAffineTransform(translationX: (S - box.width)/2 - box.minX, y: (S - box.height)/2 - box.minY)
let text = glyphs.copy(using: &move)!
let tb = text.boundingBoxOfPath
// Drop shadow under the glass.
x.saveGState(); x.setShadow(offset: CGSize(width: 0, height: -28), blur: 60, color: c(0,15,70,0.55))
x.addPath(text); x.setFillColor(c(200,235,255,0.55)); x.fillPath(); x.restoreGState()
// Glass body: bright at the top, clearer through the middle, a glow at the bottom.
x.saveGState(); x.addPath(text); x.clip()
linear(x, [c(255,255,255,0.97), c(235,248,255,0.72), c(185,225,255,0.60), c(240,252,255,0.92)], CGPoint(x: tb.minX, y: tb.maxY), CGPoint(x: tb.minX + 120, y: tb.minY))
// Inner edge light: strokes clipped to the letters.
x.addPath(text); x.setStrokeColor(c(255,255,255,0.35)); x.setLineWidth(40); x.strokePath()
x.addPath(text); x.setStrokeColor(c(255,255,255,0.85)); x.setLineWidth(14); x.strokePath()
x.restoreGState()
// Specular rim, stronger top-left and bottom-right.
x.saveGState()
x.addPath(text.copy(strokingWithWidth: 6, lineCap: .round, lineJoin: .round, miterLimit: 2)); x.clip()
linear(x, [c(255,255,255,1), c(255,255,255,0.15), c(255,255,255,0.9)], CGPoint(x: tb.minX, y: tb.maxY), CGPoint(x: tb.maxX, y: tb.minY))
x.restoreGState()
let big = x.makeImage()!
func save(_ n: Int, _ name: String) {
    let o = ctx(n); o.interpolationQuality = .high; o.draw(big, in: CGRect(x: 0, y: 0, width: n, height: n))
    let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: CommandLine.arguments[1] + "/" + name) as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(d, o.makeImage()!, nil); _ = CGImageDestinationFinalize(d)
}
if CommandLine.arguments.count > 2 {
    save(1024, "i4-1024.png")
} else {
    for (n, name) in [(57,"Icon.png"),(114,"Icon@2x.png"),(60,"Icon-60.png"),(120,"Icon-60@2x.png"),(40,"Icon-40.png"),(80,"Icon-40@2x.png"),(29,"Icon-29.png"),(58,"Icon-29@2x.png"),(72,"Icon-72.png"),(144,"Icon-72@2x.png")] { save(n, name) }
}
