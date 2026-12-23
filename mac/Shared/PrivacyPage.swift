import AppKit
import CoreText

// Render only synthetic artwork. The in-app preview and both opaque covers share
// this renderer. No wallpaper, windows, host name or session information is read.
enum PrivacyPage {
    static func image(width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, width <= 16384, height <= 16384,
              width * height <= 40_000_000,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let c = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let w = CGFloat(width), h = CGFloat(height)
        let point = min(h / 900, w / 990)
        func color(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
            let components = [CGFloat(hex >> 16 & 255) / 255, CGFloat(hex >> 8 & 255) / 255,
                              CGFloat(hex & 255) / 255, alpha]
            return CGColor(colorSpace: space, components: components)!
        }
        func gradient(_ colors: [CGColor]) -> CGGradient {
            CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!
        }
        func glow(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ hex: Int, _ alpha: CGFloat) {
            let center = CGPoint(x: x, y: y)
            c.drawRadialGradient(gradient([color(hex, alpha), color(hex, alpha * 0.35), color(hex, 0)]),
                                 startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
        }
        func centered(_ text: String, y: CGFloat, size: CGFloat, weight: NSFont.Weight,
                      tracking: CGFloat, ink: CGColor) {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: size, weight: weight), .kern: tracking,
                .foregroundColor: NSColor(cgColor: ink)!
            ]))
            let bounds = CTLineGetBoundsWithOptions(line, [.useGlyphPathBounds])
            c.textMatrix = .identity
            c.textPosition = CGPoint(x: -bounds.midX, y: y - bounds.midY)
            CTLineDraw(line, c)
        }

        // Use a solid first layer, including underneath all antialiased edges.
        c.setFillColor(color(0x07141F))
        c.fill(CGRect(x: 0, y: 0, width: w, height: h))
        c.drawLinearGradient(gradient([color(0x071320), color(0x0D2431), color(0x09212A)]),
                             start: CGPoint(x: w * 0.77, y: 0), end: CGPoint(x: w * 0.23, y: h),
                             options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        glow(w * 0.13, h * 1.15, max(w, h) * 0.82, 0x19978D, 0.28)
        glow(w, h * 0.18, max(w, h) * 0.63, 0x3263BF, 0.25)

        // Translucent contour lines stay near the edges, leaving a quiet central area.
        func veil(_ left: Bool) {
            c.saveGState()
            if !left { c.translateBy(x: w, y: 0); c.scaleBy(x: -1, y: 1) }
            let tone = left ? 0x5CF7D1 : 0x74B5FF
            let depth: CGFloat = left ? 0.77 : 0.585
            func trace(_ t: CGFloat) -> CGMutablePath {
                let p = CGMutablePath()
                p.move(to: CGPoint(x: -0.05 * w, y: (depth + 0.17 - 0.60 * t) * h))
                p.addCurve(to: CGPoint(x: w * (0.72 - 0.085 * t), y: -0.05 * h),
                           control1: CGPoint(x: (0.175 + 0.14 * t) * w, y: (depth - 0.11 - 0.76 * t) * h),
                           control2: CGPoint(x: (0.10 + 0.30 * t) * w, y: (0.02 + 0.42 * t) * h))
                return p
            }
            c.saveGState()
            let edge = trace(0)
            edge.addLine(to: CGPoint(x: -w * 0.05, y: -h * 0.05))
            edge.closeSubpath()
            c.addPath(edge)
            c.clip()
            glow(w * 0.01, h * (depth - 0.32), w * 0.51, tone, 0.16)
            c.restoreGState()
            c.setLineWidth(max(0.5, point * 0.82))
            for index in 0...64 {
                let t = CGFloat(index) / 64
                let a = 0.035 + 0.13 * (1 - t) * (1 - t)
                c.setStrokeColor(color(tone, a))
                c.addPath(trace(t))
                c.strokePath()
            }
            c.restoreGState()
        }
        veil(true)
        veil(false)
        c.saveGState()
        c.translateBy(x: w / 2, y: h / 2)
        c.scaleBy(x: point, y: point)
        glow(0, 67, 284, 0x33DEC5, 0.10)
        c.saveGState()
        c.translateBy(x: 0, y: 68)
        func disk(_ radius: CGFloat) -> CGRect {
            CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2)
        }
        for (r, alpha) in [(87.0, 0.08), (73.0, 0.14)] {
            c.setStrokeColor(color(0x9DF6ED, alpha))
            c.setLineWidth(1)
            c.strokeEllipse(in: disk(r))
        }
        c.saveGState()
        c.addEllipse(in: disk(60))
        c.clip()
        c.drawLinearGradient(gradient([color(0x27665F), color(0x153F49), color(0x132E40)]),
                             start: CGPoint(x: -28, y: 56), end: CGPoint(x: 27, y: -56), options: [])
        glow(-22, 58, 69, 0x69FFE0, 0.26)
        c.restoreGState()
        c.setStrokeColor(color(0x95FFE2, 0.36))
        c.setLineWidth(1.2)
        c.strokeEllipse(in: disk(60))
        // Closed padlock with a rounded shackle and a small keyway.
        c.setLineCap(.round)
        c.setStrokeColor(color(0xB2FBE9))
        c.setLineWidth(5.2)
        c.move(to: CGPoint(x: -14, y: 2))
        c.addLine(to: CGPoint(x: -14, y: 13))
        c.addArc(center: CGPoint(x: 0, y: 13), radius: 14, startAngle: .pi, endAngle: 0, clockwise: true)
        c.addLine(to: CGPoint(x: 14, y: 2))
        c.strokePath()
        c.setFillColor(color(0xA5F4DB))
        c.addPath(CGPath(roundedRect: CGRect(x: -23, y: -24, width: 46, height: 33),
                         cornerWidth: 8, cornerHeight: 8, transform: nil))
        c.fillPath()
        c.setFillColor(color(0x123D42))
        c.fillEllipse(in: CGRect(x: -4, y: -10, width: 8, height: 8))
        c.setLineWidth(4)
        c.setStrokeColor(color(0x123D42))
        c.move(to: CGPoint(x: 0, y: -7))
        c.addLine(to: CGPoint(x: 0, y: -14))
        c.strokePath()
        c.restoreGState()
        centered("隐私模式", y: -69, size: 41, weight: .medium, tracking: 4, ink: color(0xF0FAF8))
        c.restoreGState()

        c.saveGState()
        c.translateBy(x: w / 2, y: 0.075 * h)
        c.scaleBy(x: point, y: point)
        c.setLineWidth(3.3)
        c.setLineCap(.round)
        c.setStrokeColor(color(0xA7DCD8, 0.83))
        for (x, a, b) in [(-34.0, -3.0, 2.0), (-28, -7, 9), (-22, -9, 4), (-16, -5, 1)] {
            c.move(to: CGPoint(x: x, y: a))
            c.addLine(to: CGPoint(x: x, y: b))
            c.strokePath()
        }
        c.setFillColor(color(0xA7DCD8, 0.83))
        c.fillEllipse(in: CGRect(x: -23.7, y: 7, width: 3.4, height: 3.4))
        c.translateBy(x: 14, y: 0)
        centered("触界", y: 0, size: 18, weight: .medium, tracking: 2, ink: color(0xB0D0D3, 0.85))
        c.restoreGState()
        return c.makeImage()
    }
}
