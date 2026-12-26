// Deterministic synthetic image lineages; originals remain separate from their variants.
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let base = URL(fileURLWithPath: CommandLine.arguments[1])
let count = Int(CommandLine.arguments.dropFirst(2).first ?? "24")!
for name in ["origin", "one", "two", "samples"] { try FileManager.default.createDirectory(at: base.appendingPathComponent(name), withIntermediateDirectories: true) }
func scene(_ seed: Int, edit: Bool = false, flat: Bool = false) -> CGImage {
    var rgb = [UInt8](repeating: 0, count: 512 * 384 * 4)
    for y in 0..<384 { for x in 0..<512 {
        let i = (y*512+x)*4
        let a = Double(x)/511, b = Double(y)/383
        let s = Double(seed+1)
        rgb[i] = UInt8(max(0,min(255, 110 + 85*sin(a*(2+s.truncatingRemainder(dividingBy: 5))*3.1 + b*2+s))))
        rgb[i+1] = UInt8(max(0,min(255, 120 + 95*cos(b*(2+s.truncatingRemainder(dividingBy: 7))*2.4 + a+s/2))))
        rgb[i+2] = UInt8(max(0,min(255, 115 + 90*sin(a*3.5-b*4+s*2))))
        rgb[i+3] = 255
        if flat { rgb[i] = 80;rgb[i+1] = 80;rgb[i+2] = 80 }
        if edit && x>170 && x<220 && y>130 && y<155 { rgb[i] = 255;rgb[i+1] = 255;rgb[i+2] = 255 }
    }}
    let provider = CGDataProvider(data: Data(rgb) as CFData)!
    return CGImage(width:512,height:384,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:512*4,
        space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.noneSkipLast.rawValue),
        provider:provider,decode:nil,shouldInterpolate:true,intent:.defaultIntent)!
}
func write(_ image: CGImage, _ folder: String, _ name: String, jpeg: Bool = false, heic: Bool = false, orientation: Int = 1, small: Bool = false) throws {
    var image = image
    if small {
        let ctx = CGContext(data:nil,width:256,height:192,bitsPerComponent:8,bytesPerRow:256*4,
            space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.interpolationQuality = .high;ctx.draw(image,in:CGRect(x:0,y:0,width:256,height:192));image = ctx.makeImage()!
    }
    let url = base.appendingPathComponent(folder).appendingPathComponent(name)
    let dest = CGImageDestinationCreateWithURL(url as CFURL,(heic ? UTType.heic.identifier : (jpeg ? UTType.jpeg.identifier : UTType.png.identifier)) as CFString,1,nil)!
    CGImageDestinationAddImage(dest,image,[kCGImageDestinationLossyCompressionQuality:0.88,kCGImagePropertyOrientation:orientation] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { fatalError("fixture write failed") }
}
for i in 0..<count {
    let seed = i < count/2 ? i : 1000+i // disjoint threshold-tuning/held-out lineages
    let original = scene(seed)
    let filename = String(format:"%05d",i)
    try write(original,"origin",filename+".png")
    // Half of held-out variants are smaller; one third carry orientation metadata.
    try write(original,"one",filename+"-variant.jpg",jpeg:true,orientation:i%3==0 ? 6 : 1,small:i%2==0)
    try write(scene(seed,edit:true),"two",filename+"-edited.png")
}
try write(scene(1,flat:true),"origin","flat.png")
try write(scene(1,flat:true),"one","flat.jpg",jpeg:true)
try Data("corrupt image".utf8).write(to:base.appendingPathComponent("origin/corrupt.jpg"))
try Data("resource sidecar".utf8).write(to:base.appendingPathComponent("origin/sidecar.xmp"))
try Data("resource sidecar".utf8).write(to:base.appendingPathComponent("one/renamed.xmp"))

try write(scene(0),"samples","sdr.heic",heic:true)
