import Foundation
import CoreGraphics
import ImageIO

// The same two display outlines and touch point used in the host and tablet.
for points in [16,32,128,256,512] {
    for scale in [1,2] {
        let pixels = points * scale
        let base = URL(fileURLWithPath:CommandLine.arguments[1])
        let suffix = scale == 2 ? "@2x" : ""
        let path = base.appendingPathComponent("icon_\(points)x\(points)\(suffix).png")
        let ctx = CGContext(data:nil,width:pixels,height:pixels,bitsPerComponent:8,bytesPerRow:0,
          space:CGColorSpaceCreateDeviceRGB(),bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.scaleBy(x:CGFloat(pixels)/48,y:CGFloat(pixels)/48)
        ctx.setFillColor(red:0.075,green:0.12,blue:0.15,alpha:1)
        ctx.addPath(CGPath(roundedRect:CGRect(x:4,y:4,width:40,height:40),cornerWidth:9,cornerHeight:9,transform:nil))
        ctx.fillPath()
        ctx.setStrokeColor(red:0.97,green:0.98,blue:0.99,alpha:1)
        ctx.setLineJoin(.round)
        ctx.setLineWidth(2.2)
        func display(_ x:CGFloat,_ y:CGFloat) {
            let path = CGPath(roundedRect:CGRect(x:x,y:y,width:20,height:14),cornerWidth:3,cornerHeight:3,transform:nil)
            ctx.addPath(path)
            ctx.drawPath(using:.fillStroke)
        }
        display(10,21)
        display(18,13)
        ctx.setFillColor(red:0.18,green:0.77,blue:0.71,alpha:1)
        ctx.fillEllipse(in:CGRect(x:22,y:18,width:4.6,height:4.6))
        let file = CGImageDestinationCreateWithURL(path as CFURL,"public.png" as CFString,1,nil)!
        CGImageDestinationAddImage(file,ctx.makeImage()!,nil)
        precondition(CGImageDestinationFinalize(file))
    }
}

// Package PNG-backed ICNS elements without depending on a GUI login session.
func sizeField(_ x:Int) -> Data {
    var n = UInt32(x).bigEndian
    return withUnsafeBytes(of:&n) { Data($0) }
}
let folder = URL(fileURLWithPath:CommandLine.arguments[1])
let mapping = [("icp4",16,1),("ic11",16,2),("icp5",32,1),("ic12",32,2),
               ("ic07",128,1),("ic13",128,2),("ic08",256,1),("ic14",256,2),
               ("ic09",512,1),("ic10",512,2)]
var contents = Data()
for (id,n,density) in mapping {
    let name = "icon_\(n)x\(n)" + (density == 1 ? "" : "@2x") + ".png"
    let image = try Data(contentsOf:folder.appendingPathComponent(name))
    contents += Data(id.utf8) + sizeField(image.count+8) + image
}
let result = Data("icns".utf8) + sizeField(contents.count+8) + contents
try result.write(to: URL(fileURLWithPath:CommandLine.arguments[2]))
