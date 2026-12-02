// A black 640x960 launch image: without it iOS would not give the app the full screen.
import CoreGraphics
import Foundation
import ImageIO
let c = CGContext(data: nil, width: 640, height: 960, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: CommandLine.arguments[1]) as CFURL, "public.png" as CFString, 1, nil)!
CGImageDestinationAddImage(d, c.makeImage()!, nil); _ = CGImageDestinationFinalize(d)
