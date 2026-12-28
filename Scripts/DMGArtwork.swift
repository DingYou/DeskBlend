import AppKit

let scratch = URL(fileURLWithPath: CommandLine.arguments[1])

func image(_ width: Int, _ height: Int, scale: CGFloat, draw: (CGContext) -> Void) -> NSBitmapImageRep {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.scaleBy(x: scale, y: scale)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    draw(context)
    NSGraphicsContext.restoreGraphicsState()
    return NSBitmapImageRep(cgImage: context.makeImage()!)
}

func color(_ rgb: Int) -> NSColor {
    NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: 1)
}

func window(_ ctx: CGContext) {
    let rect = CGRect(x: 0, y: 0, width: 600, height: 354)
    NSGradient(starting: color(0xeaf3ff), ending: color(0xf9fcff))!.draw(in: rect, angle: 90)
    func title(_ text: String, at y: CGFloat, size: CGFloat, weight: NSFont.Weight, ink: Int) {
        let line = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color(ink)
        ])
        line.draw(at: CGPoint(x: round(300 - line.size().width / 2), y: y))
    }
    title("首次安装请拖到右侧", at: 290, size: 21, weight: .semibold, ink: 0x173258)
    title("更新请双击左侧的 DeskBlend", at: 56, size: 18, weight: .semibold, ink: 0x173258)
    title("无需提前退出旧版", at: 30, size: 13, weight: .regular, ink: 0x496483)
    ctx.setStrokeColor(color(0x2679da).cgColor)
    ctx.setLineWidth(5)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.move(to: CGPoint(x: 272, y: 198))
    ctx.addLine(to: CGPoint(x: 328, y: 198))
    ctx.move(to: CGPoint(x: 312, y: 214))
    ctx.addLine(to: CGPoint(x: 328, y: 198))
    ctx.addLine(to: CGPoint(x: 312, y: 182))
    ctx.strokePath()
}

for scale in [1, 2] {
    let suffix = scale == 1 ? "" : "@2x"
    let background = image(600 * scale, 354 * scale, scale: CGFloat(scale), draw: window)
    try background.representation(using: .tiff, properties: [.compressionMethod: NSBitmapImageRep.TIFFCompression.lzw.rawValue])!
        .write(to: scratch.appendingPathComponent("window\(suffix).tiff"))
}
