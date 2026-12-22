import AppKit

let target = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: rgb, components: [r, g, b, a])!
}
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let side = size * scale
        let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                            bytesPerRow: 0, space: rgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let unit = CGFloat(side) / 1024
        ctx.scaleBy(x: unit, y: unit)
        func box(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
            CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        }
        let tile = box(CGRect(x: 102, y: 102, width: 820, height: 820), 188)
        ctx.saveGState()
        ctx.setShadow(offset: .init(width: 0, height: -10), blur: 22, color: color(0, 0.05, 0.22, 0.3))
        ctx.addPath(tile); ctx.setFillColor(color(0.07, 0.23, 0.65)); ctx.fillPath()
        ctx.restoreGState()
        ctx.addPath(tile); ctx.clip()
        let gradient = CGGradient(colorsSpace: rgb, colors: [
            color(0.15, 0.85, 0.86), color(0.03, 0.50, 0.94), color(0.10, 0.17, 0.67)
        ] as CFArray, locations: [0, 0.51, 1])!
        ctx.drawLinearGradient(gradient, start: .init(x: 260, y: 926), end: .init(x: 785, y: 103),
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        ctx.setLineWidth(14); ctx.addPath(tile); ctx.setStrokeColor(color(1, 1, 1, 0.2)); ctx.strokePath()
        ctx.setLineJoin(.round); ctx.setLineCap(.round)
        for (i, rect) in [CGRect(x: 208, y: 396, width: 370, height: 277),
                          CGRect(x: 456, y: 478, width: 356, height: 263)].enumerated() {
            let shape = box(rect, 49)
            ctx.setFillColor(i == 0 ? color(0.22, 0.91, 1, 0.54) : color(0.11, 0.33, 0.76, 0.9))
            ctx.addPath(shape); ctx.fillPath()
            ctx.setStrokeColor(color(1, 1, 1, i == 0 ? 0.74 : 1)); ctx.setLineWidth(34)
            ctx.addPath(shape); ctx.strokePath()
        }
        ctx.setShadow(offset: .init(width: 0, height: -12), blur: 20, color: color(0.02, 0.1, 0.5, 0.6))
        let arrow = CGMutablePath()
        arrow.move(to: .init(x: 388, y: 569))
        for p in [(663, 420), (552, 392), (627, 268), (560, 230), (489, 358), (415, 274)] {
            arrow.addLine(to: .init(x: p.0, y: p.1))
        }
        arrow.closeSubpath()
        ctx.setStrokeColor(color(0.05, 0.33, 0.8)); ctx.setLineWidth(35)
        ctx.addPath(arrow); ctx.strokePath()
        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        ctx.setFillColor(color(1, 1, 1)); ctx.setStrokeColor(color(1, 1, 1)); ctx.setLineWidth(12)
        ctx.addPath(arrow); ctx.drawPath(using: .fillStroke)
        let image = NSBitmapImageRep(cgImage: ctx.makeImage()!)
        let filename = "icon_\(size)x\(size)" + (scale == 2 ? "@2x" : "") + ".png"
        try image.representation(using: .png, properties: [:])!.write(to: target.appendingPathComponent(filename))
    }
}
