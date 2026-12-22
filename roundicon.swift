import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
let size=1024
let src=URL(fileURLWithPath:CommandLine.arguments[1])
guard let isrc=CGImageSourceCreateWithURL(src as CFURL,nil),
      let img=CGImageSourceCreateImageAtIndex(isrc,0,nil) else { exit(1) }
let cs=CGColorSpace(name:CGColorSpace.sRGB)!
let ctx=CGContext(data:nil,width:size,height:size,bitsPerComponent:8,bytesPerRow:0,space:cs,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
let rect=CGRect(x:0,y:0,width:size,height:size)
let path=CGPath(roundedRect:rect,cornerWidth:185,cornerHeight:185,transform:nil)
ctx.addPath(path); ctx.clip()
ctx.draw(img,in:rect)
let out=URL(fileURLWithPath:CommandLine.arguments[2])
let dst=CGImageDestinationCreateWithURL(out as CFURL,UTType.png.identifier as CFString,1,nil)!
CGImageDestinationAddImage(dst,ctx.makeImage()!,nil)
_=CGImageDestinationFinalize(dst)
print("ok")
