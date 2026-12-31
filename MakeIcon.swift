import AppKit
import CoreGraphics
let size = 1024
let space = CGColorSpaceCreateDeviceRGB()
let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(red: r, green: g, blue: b, alpha: a)
}
let tile = CGRect(x: 74, y: 74, width: 876, height: 876)
let outline = CGPath(roundedRect: tile, cornerWidth: 206, cornerHeight: 206, transform: nil)
ctx.addPath(outline)
ctx.setFillColor(color(0.03, 0.49, 0.50))
ctx.fillPath()
ctx.setLineCap(.round); ctx.setLineJoin(.round)
ctx.setStrokeColor(color(1, 1, 1)); ctx.setLineWidth(52)
ctx.beginPath()
ctx.move(to: CGPoint(x:512,y:746)); ctx.addLine(to: CGPoint(x:512,y:455))
ctx.move(to: CGPoint(x:382,y:573)); ctx.addLine(to: CGPoint(x:512,y:443)); ctx.addLine(to: CGPoint(x:642,y:573))
ctx.strokePath()
ctx.setStrokeColor(color(0.66,0.93,0.87)); ctx.setLineWidth(28)
for y: CGFloat in [345, 265] {
    ctx.beginPath(); ctx.move(to: CGPoint(x:278,y:y))
    ctx.addCurve(to: CGPoint(x:512,y:y), control1: CGPoint(x:356,y:y+57), control2: CGPoint(x:434,y:y-57))
    ctx.addCurve(to: CGPoint(x:746,y:y), control1: CGPoint(x:590,y:y+57), control2: CGPoint(x:668,y:y-57))
    ctx.strokePath()
}
let image = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: image)
try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
