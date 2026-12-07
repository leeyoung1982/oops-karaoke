import AppKit
import CoreGraphics

let args = CommandLine.arguments
let src = args[1], out = args[2]
let S: CGFloat = 1024
func rgb(_ h: Int) -> CGColor {
    CGColor(red: CGFloat((h >> 16) & 255) / 255, green: CGFloat((h >> 8) & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: 1)
}
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: Int(S), height: Int(S), bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.translateBy(x: 0, y: S); ctx.scaleBy(x: 1, y: -1)

let tile = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerWidth: 186, cornerHeight: 186, transform: nil)
ctx.addPath(tile); ctx.setFillColor(rgb(0xF3F0EA)); ctx.fillPath()
ctx.addPath(tile); ctx.setStrokeColor(rgb(0xE2DDD3)); ctx.setLineWidth(4); ctx.strokePath()

let img = NSImage(contentsOfFile: src)!.cgImage(forProposedRect: nil, context: nil, hints: nil)!
let k: CGFloat = 0.98, ox: CGFloat = 512 - 400 * k - 6, oy: CGFloat = 512 - 400 * k - 44 + 40
ctx.saveGState()
ctx.translateBy(x: ox, y: oy); ctx.scaleBy(x: k, y: k)
ctx.saveGState()
ctx.translateBy(x: 0, y: 800); ctx.scaleBy(x: 1, y: -1)
ctx.draw(img, in: CGRect(x: 0, y: 0, width: 800, height: 800))
ctx.restoreGState()

// microphone, in cutout coordinates
let head = CGPoint(x: 432, y: 508), tail = CGPoint(x: 474, y: 584)
let ang = atan2(tail.y - head.y, tail.x - head.x)
ctx.saveGState()
ctx.translateBy(x: head.x, y: head.y); ctx.rotate(by: ang)
let len = hypot(tail.x - head.x, tail.y - head.y)
let handle = CGMutablePath()
handle.move(to: CGPoint(x: 14, y: -15)); handle.addLine(to: CGPoint(x: len, y: -10))
handle.addArc(center: CGPoint(x: len, y: 0), radius: 10, startAngle: -.pi / 2, endAngle: .pi / 2, clockwise: false)
handle.addLine(to: CGPoint(x: 14, y: 15)); handle.closeSubpath()
ctx.addPath(handle); ctx.setFillColor(rgb(0xF3F0EA)); ctx.fillPath()
ctx.setFillColor(rgb(0x5C7544)); ctx.fill(CGRect(x: 26, y: -16, width: 9, height: 32))
ctx.addEllipse(in: CGRect(x: -31, y: -31, width: 62, height: 62)); ctx.setFillColor(rgb(0xFF5A05)); ctx.fillPath()
ctx.setStrokeColor(rgb(0xD63F04)); ctx.setLineWidth(3.5); ctx.setLineCap(.round)
ctx.addArc(center: CGPoint(x: 18, y: 0), radius: 34, startAngle: .pi * 0.78, endAngle: .pi * 1.22, clockwise: false); ctx.strokePath()
ctx.addArc(center: CGPoint(x: 34, y: 0), radius: 34, startAngle: .pi * 0.80, endAngle: .pi * 1.20, clockwise: false); ctx.strokePath()
// gripping hand
ctx.addEllipse(in: CGRect(x: 44, y: -24, width: 44, height: 48)); ctx.setFillColor(rgb(0x262D2F)); ctx.fillPath()
ctx.restoreGState()

// notes
func note(_ x: CGFloat, _ y: CGFloat, _ s: CGFloat, _ c: Int, _ tilt: CGFloat) {
    ctx.saveGState()
    ctx.translateBy(x: x, y: y); ctx.rotate(by: tilt); ctx.scaleBy(x: s, y: s)
    ctx.setFillColor(rgb(c)); ctx.setStrokeColor(rgb(c))
    ctx.saveGState(); ctx.translateBy(x: 0, y: 0); ctx.rotate(by: -0.35)
    ctx.addEllipse(in: CGRect(x: -15, y: -10, width: 30, height: 20)); ctx.fillPath(); ctx.restoreGState()
    ctx.setLineWidth(6); ctx.setLineCap(.round)
    ctx.move(to: CGPoint(x: 12, y: -3)); ctx.addLine(to: CGPoint(x: 12, y: -62)); ctx.strokePath()
    let flag = CGMutablePath()
    flag.move(to: CGPoint(x: 12, y: -62))
    flag.addQuadCurve(to: CGPoint(x: 36, y: -34), control: CGPoint(x: 36, y: -54))
    flag.addQuadCurve(to: CGPoint(x: 12, y: -46), control: CGPoint(x: 28, y: -46))
    flag.closeSubpath()
    ctx.addPath(flag); ctx.fillPath()
    ctx.restoreGState()
}
note(612, 388, 0.95, 0xFF5A05, 0.18)
note(676, 468, 0.68, 0x5C7544, -0.12)
note(178, 420, 0.62, 0x5C7544, -0.2)
ctx.restoreGState()

let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
