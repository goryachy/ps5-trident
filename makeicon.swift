import Foundation
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers

let size = 1024
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                          bytesPerRow: 0, space: cs,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { exit(1) }

let rect = CGRect(x: 0, y: 0, width: size, height: size)
let r: CGFloat = 185
let round = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
ctx.addPath(round); ctx.clip()

// градиент фон
let colors = [CGColor(red: 0.12, green: 0.13, blue: 0.33, alpha: 1),
              CGColor(red: 0.42, green: 0.17, blue: 0.56, alpha: 1)] as CFArray
let grad = CGGradient(colorsSpace: cs, colors: colors, locations: [0, 1])!
ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: size), end: CGPoint(x: size, y: 0), options: [])

// эмодзи 🦑 по центру
let font = CTFontCreateWithName("AppleColorEmoji" as CFString, 600, nil)
let astr = NSAttributedString(string: "🦑",
    attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
let line = CTLineCreateWithAttributedString(astr)
let b = CTLineGetImageBounds(line, ctx)
ctx.textPosition = CGPoint(x: (CGFloat(size) - b.width) / 2 - b.minX,
                           y: (CGFloat(size) - b.height) / 2 - b.minY)
CTLineDraw(line, ctx)

guard let img = ctx.makeImage() else { exit(1) }
let out = URL(fileURLWithPath: CommandLine.arguments[1])
guard let dest = CGImageDestinationCreateWithURL(out as CFURL, UTType.png.identifier as CFString, 1, nil) else { exit(1) }
CGImageDestinationAddImage(dest, img, nil)
if !CGImageDestinationFinalize(dest) { exit(1) }
print("icon written: \(out.path)")
