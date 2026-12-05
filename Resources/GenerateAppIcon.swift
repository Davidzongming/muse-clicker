// Rebuild from the project root:
// xcrun swift Resources/GenerateAppIcon.swift Resources
// iconutil -c icns Resources/AppIcon.iconset -o Resources/AppIcon.icns
import AppKit

func color(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: red / 255, green: green / 255, blue: blue / 255, alpha: alpha)
}

func renderIcon(pixels: Int) -> CGImage {
    // Supersample every size, including the 1024 master, for smooth vector edges.
    let resolution = pixels * 2
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = CGContext(data: nil, width: resolution, height: resolution,
                            bitsPerComponent: 8, bytesPerRow: resolution * 4,
                            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.scaleBy(x: CGFloat(resolution) / 1024, y: CGFloat(resolution) / 1024)
    context.translateBy(x: 0, y: 1024)
    context.scaleBy(x: 1, y: -1)
    context.setAllowsAntialiasing(true)

    let tile = CGPath(roundedRect: CGRect(x: 76, y: 76, width: 872, height: 872),
                      cornerWidth: 196, cornerHeight: 196, transform: nil)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: 12), blur: 22, color: color(23, 20, 65, 0.25))
    context.addPath(tile)
    context.setFillColor(color(43, 43, 115))
    context.fillPath()
    context.restoreGState()
    context.saveGState()
    context.addPath(tile)
    context.clip()
    let gradient = CGGradient(colorsSpace: space,
                              colors: [color(27, 35, 91), color(63, 49, 143), color(121, 65, 191)] as CFArray,
                              locations: [0, 0.48, 1])!
    context.drawLinearGradient(gradient, start: CGPoint(x: 150, y: 100), end: CGPoint(x: 880, y: 950), options: [])
    let glow = CGGradient(colorsSpace: space,
                         colors: [color(164, 147, 255, 0.23), color(164, 147, 255, 0)] as CFArray,
                         locations: [0, 1])!
    context.drawRadialGradient(glow, startCenter: CGPoint(x: 330, y: 190), startRadius: 0,
                               endCenter: CGPoint(x: 330, y: 190), endRadius: 670, options: [])
    context.restoreGState()
    context.addPath(tile)
    context.setStrokeColor(color(255, 255, 255, 0.16))
    context.setLineWidth(2)
    context.strokePath()

    let card = CGPath(roundedRect: CGRect(x: 222, y: 278, width: 552, height: 408),
                      cornerWidth: 60, cornerHeight: 60, transform: nil)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: 18), blur: 30, color: color(15, 14, 56, 0.28))
    context.addPath(card)
    context.setFillColor(color(255, 255, 255))
    context.fillPath()
    context.restoreGState()
    context.addPath(card)
    context.setStrokeColor(color(224, 225, 247))
    context.setLineWidth(3)
    context.strokePath()

    // A single, bold approval mark remains readable at Dock and Finder sizes.
    context.setLineCap(.round)
    context.setLineJoin(.round)
    context.setStrokeColor(color(34, 181, 118))
    context.setLineWidth(45)
    context.move(to: CGPoint(x: 352, y: 475))
    context.addLine(to: CGPoint(x: 440, y: 557))
    context.addLine(to: CGPoint(x: 612, y: 389))
    context.strokePath()

    // Two restrained click echoes sit behind the cursor tip.
    for (radius, alpha, width): (CGFloat, CGFloat, CGFloat) in [(51, 0.65, 9), (78, 0.28, 7)] {
        context.setStrokeColor(color(149, 129, 242, alpha))
        context.setLineWidth(width)
        context.addArc(center: CGPoint(x: 611, y: 567), radius: radius,
                       startAngle: .pi * 0.93, endAngle: .pi * 1.73, clockwise: false)
        context.strokePath()
    }

    let cursor = CGMutablePath()
    cursor.move(to: CGPoint(x: 606, y: 555))
    cursor.addLine(to: CGPoint(x: 781, y: 674))
    cursor.addLine(to: CGPoint(x: 703, y: 695))
    cursor.addLine(to: CGPoint(x: 749, y: 789))
    cursor.addLine(to: CGPoint(x: 700, y: 813))
    cursor.addLine(to: CGPoint(x: 654, y: 719))
    cursor.addLine(to: CGPoint(x: 609, y: 774))
    cursor.closeSubpath()
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: 9), blur: 14, color: color(20, 16, 58, 0.30))
    context.addPath(cursor)
    context.setFillColor(color(255, 255, 255))
    context.setStrokeColor(color(55, 46, 113))
    context.setLineWidth(14)
    context.drawPath(using: .fillStroke)
    context.restoreGState()

    let full = context.makeImage()!
    let output = CGContext(data: nil, width: pixels, height: pixels,
                           bitsPerComponent: 8, bytesPerRow: pixels * 4,
                           space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    output.interpolationQuality = .high
    output.draw(full, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
    return output.makeImage()!
}

let resources = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "Resources", isDirectory: true)
let iconset = resources.appendingPathComponent("AppIcon.iconset", isDirectory: true)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
func writePNG(_ pixels: Int, to url: URL) throws {
    let bitmap = NSBitmapImageRep(cgImage: renderIcon(pixels: pixels))
    try bitmap.representation(using: .png, properties: [:])!.write(to: url)
}
try writePNG(1024, to: resources.appendingPathComponent("AppIcon-1024.png"))
for points in [16, 32, 128, 256, 512] {
    try writePNG(points, to: iconset.appendingPathComponent("icon_\(points)x\(points).png"))
    try writePNG(points * 2, to: iconset.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}
print("Generated 1024 × 1024 master and all 10 iconset representations.")
