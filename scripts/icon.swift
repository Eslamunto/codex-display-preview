// Rebuild the app's native vector mark with swift scripts/icon.swift from the repository root.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let folder = URL(fileURLWithPath:"ios/Display/Assets.xcassets/AppIcon.appiconset")
try FileManager.default.createDirectory(at:folder, withIntermediateDirectories:true)
let rgb = CGColorSpace(name:CGColorSpace.sRGB)!
let context = CGContext(data:nil,width:1024,height:1024,bitsPerComponent:8,bytesPerRow:4096,space:rgb,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)!
let center = CGPoint(x:512,y:512)
let gradient = CGGradient(colorsSpace:rgb, colors:[CGColor(red:0.058,green:0.265,blue:0.275,alpha:1),CGColor(red:0.012,green:0.044,blue:0.071,alpha:1)] as CFArray,locations:[0,1])!
context.drawRadialGradient(gradient,startCenter:center,startRadius:15,endCenter:center,endRadius:705,options:.drawsAfterEndLocation)
context.setLineCap(.round)
for r in [240,390,436,482,528] {
    context.setStrokeColor(red:0.38,green:0.97,blue:0.83,alpha:0.09)
    context.setLineWidth(2)
    context.strokeEllipse(in:CGRect(x:512-r,y:512-r,width:r*2,height:r*2))
}
let sea = CGColor(red:0.44,green:1,blue:0.847,alpha:1)
context.setStrokeColor(sea)
context.setLineWidth(72)
for i in 0..<3 {
    let start:CGFloat = CGFloat(120*i+14) * .pi/180
    context.addArc(center:center,radius:310,startAngle:start,endAngle:start + 90 * .pi / 180,clockwise:false)
    context.strokePath()
}
context.setFillColor(sea)
context.fillEllipse(in:CGRect(x:380,y:380,width:264,height:264))
let dest = CGImageDestinationCreateWithURL(folder.appendingPathComponent("Icon.png") as CFURL,UTType.png.identifier as CFString,1,nil)!
CGImageDestinationAddImage(dest,context.makeImage()!,nil)
precondition(CGImageDestinationFinalize(dest))
