import AppKit

@MainActor
enum GlassFolderIcon {
    static let small = make(width: 21)
    static let thumbnail = make(width: 56)

    private static func make(width: CGFloat) -> NSImage {
        let image = NSImage(size: CGSize(width: width, height: width * 52 / 64), flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            defer { context.restoreGState() }
            context.translateBy(x: rect.minX, y: rect.minY)
            context.scaleBy(x: rect.width / 64, y: rect.height / 52)

            let back = CGMutablePath()
            back.move(to: CGPoint(x: 5, y: 14))
            back.addLine(to: CGPoint(x: 5, y: 39))
            back.addQuadCurve(to: CGPoint(x: 13, y: 47), control: CGPoint(x: 5, y: 47))
            back.addLine(to: CGPoint(x: 24, y: 47))
            back.addQuadCurve(to: CGPoint(x: 29, y: 44), control: CGPoint(x: 27, y: 47))
            back.addLine(to: CGPoint(x: 33, y: 40))
            back.addLine(to: CGPoint(x: 51, y: 40))
            back.addQuadCurve(to: CGPoint(x: 59, y: 32), control: CGPoint(x: 59, y: 40))
            back.addLine(to: CGPoint(x: 59, y: 14))
            back.closeSubpath()

            let front = CGMutablePath()
            front.move(to: CGPoint(x: 11, y: 7))
            front.addQuadCurve(to: CGPoint(x: 6, y: 13), control: CGPoint(x: 7, y: 7))
            front.addLine(to: CGPoint(x: 3, y: 28))
            front.addQuadCurve(to: CGPoint(x: 9, y: 35), control: CGPoint(x: 2, y: 35))
            front.addLine(to: CGPoint(x: 55, y: 35))
            front.addQuadCurve(to: CGPoint(x: 61, y: 28), control: CGPoint(x: 62, y: 35))
            front.addLine(to: CGPoint(x: 58, y: 13))
            front.addQuadCurve(to: CGPoint(x: 53, y: 7), control: CGPoint(x: 57, y: 7))
            front.closeSubpath()

            context.setShadow(offset: CGSize(width: 0, height: -1.3), blur: 2.8, color: color(0x1B3379, alpha: 0.43))
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            shade(back, colors: [color(0x9AE8FC), color(0x337DD9), color(0x5C5BC1)],
                  from: CGPoint(x: 8, y: 47), to: CGPoint(x: 56, y: 18), in: context)
            shade(front, colors: [color(0xD7FCFF, alpha: 0.96), color(0x71C6F8, alpha: 0.87), color(0x726CE3, alpha: 0.90)],
                  from: CGPoint(x: 12, y: 36), to: CGPoint(x: 50, y: 6), in: context)
            shade(front.copy(strokingWithWidth: 1.35, lineCap: .round, lineJoin: .round, miterLimit: 0),
                  colors: [color(0xF1FFFF, alpha: 0.93), color(0x648CCA, alpha: 0.3), color(0x544BBE, alpha: 0.78)],
                  from: CGPoint(x: 10, y: 36), to: CGPoint(x: 56, y: 6), in: context)
            context.endTransparencyLayer()
            return true
        }
        image.accessibilityDescription = "Folder"
        return image
    }

    private static func shade(_ path: CGPath, colors: [CGColor], from start: CGPoint, to end: CGPoint, in context: CGContext) {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil) else { return }
        context.saveGState()
        context.addPath(path)
        context.clip()
        context.drawLinearGradient(gradient, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        context.restoreGState()
    }

    private static func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
        CGColor(red: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: alpha)
    }
}
