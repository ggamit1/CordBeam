import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

func rgb(_ value: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(red: CGFloat((value >> 16) & 255) / 255,
            green: CGFloat((value >> 8) & 255) / 255,
            blue: CGFloat(value & 255) / 255, alpha: alpha)
}

func rounded(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, radius: CGFloat) -> CGPath {
    CGPath(roundedRect: CGRect(x: x, y: y, width: width, height: height),
           cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func wash(_ context: CGContext, colors: [CGColor], from top: CGPoint, to bottom: CGPoint) {
    guard let gradient = CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: nil) else { return }
    context.drawLinearGradient(gradient, start: top, end: bottom, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

func fill(_ path: CGPath, color: CGColor, on context: CGContext) {
    context.addPath(path)
    context.setFillColor(color)
    context.fillPath()
}

func shade(_ path: CGPath, colors: [CGColor], from top: CGPoint, to bottom: CGPoint, on context: CGContext) {
    context.saveGState()
    context.addPath(path)
    context.clip()
    wash(context, colors: colors, from: top, to: bottom)
    context.restoreGState()
}

func glow(at center: CGPoint, radius: CGFloat, color: CGColor, on context: CGContext) {
    guard let clear = color.copy(alpha: 0),
          let gradient = CGGradient(colorsSpace: colorSpace, colors: [color, clear] as CFArray,
                                    locations: nil) else { return }
    context.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center,
                               endRadius: radius, options: [])
}

func rim(_ path: CGPath, width: CGFloat, colors: [CGColor], from top: CGPoint, to bottom: CGPoint, on context: CGContext) {
    let edge = path.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 0)
    shade(edge, colors: colors, from: top, to: bottom, on: context)
}

func arrow(start: CGFloat, tip: CGFloat, y: CGFloat, colors: [CGColor], on context: CGContext) {
    let head: CGFloat = 43
    let back = tip > start ? tip - head : tip + head
    let path = CGMutablePath()
    path.move(to: CGPoint(x: start, y: y))
    path.addLine(to: CGPoint(x: tip, y: y))
    path.move(to: CGPoint(x: back, y: y + head))
    path.addLine(to: CGPoint(x: tip, y: y))
    path.addLine(to: CGPoint(x: back, y: y - head))
    rim(path, width: 42, colors: colors, from: CGPoint(x: start, y: y + head),
        to: CGPoint(x: tip, y: y - head), on: context)
}

func canvas(size: Int) -> CGContext? {
    guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                  bytesPerRow: 4 * size, space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.scaleBy(x: CGFloat(size) / 1024, y: CGFloat(size) / 1024)
    return context
}

func renderAppIcon(size: Int) -> CGImage? {
    guard let context = canvas(size: size) else { return nil }
    let tile = rounded(94, 103, 836, 836, radius: 190)

    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -14), blur: 28, color: rgb(0x0A1640, 0.43))
    fill(tile, color: rgb(0x172858), on: context)
    context.restoreGState()

    context.saveGState()
    context.addPath(tile)
    context.clip()
    wash(context, colors: [rgb(0x23649D), rgb(0x22356A), rgb(0x171F4B)],
         from: CGPoint(x: 165, y: 925), to: CGPoint(x: 856, y: 117))
    glow(at: CGPoint(x: 231, y: 903), radius: 600, color: rgb(0x66D7FF, 0.64), on: context)
    glow(at: CGPoint(x: 837, y: 257), radius: 575, color: rgb(0x9274F8, 0.83), on: context)
    glow(at: CGPoint(x: 337, y: 117), radius: 370, color: rgb(0x398BCB, 0.64), on: context)

    let reflection = CGMutablePath()
    reflection.move(to: CGPoint(x: 94, y: 938))
    reflection.addLine(to: CGPoint(x: 870, y: 938))
    reflection.addCurve(to: CGPoint(x: 104, y: 592),
                        control1: CGPoint(x: 713, y: 731), control2: CGPoint(x: 363, y: 649))
    reflection.closeSubpath()
    shade(reflection, colors: [rgb(0xD8F6FF, 0.23), rgb(0xD8F6FF, 0.02)],
          from: CGPoint(x: 450, y: 938), to: CGPoint(x: 426, y: 595), on: context)
    context.restoreGState()
    if size >= 64 {
        rim(rounded(99, 108, 826, 826, radius: 184), width: 8,
            colors: [rgb(0xF1FDFF, 0.85), rgb(0xABCEFF, 0.12), rgb(0xBCAAFD, 0.59)],
            from: CGPoint(x: 198, y: 930), to: CGPoint(x: 827, y: 112), on: context)
    }

    let laptop = rounded(210, 365, 496, 361, radius: 58)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -23), blur: 33, color: rgb(0x080E33, 0.68))
    fill(laptop, color: rgb(0x112D5B, 0.59), on: context)
    context.restoreGState()
    shade(laptop, colors: [rgb(0xCEEFFF, 0.92), rgb(0x8DCFFB, 0.52), rgb(0x9C9BFA, 0.75)],
          from: CGPoint(x: 222, y: 720), to: CGPoint(x: 677, y: 375), on: context)
    let display = rounded(244, 400, 428, 292, radius: 30)
    shade(display, colors: [rgb(0x265B88, 0.81), rgb(0x193665, 0.90), rgb(0x27306B, 0.82)],
          from: CGPoint(x: 254, y: 684), to: CGPoint(x: 665, y: 408), on: context)
    if size >= 64 {
        rim(rounded(216, 371, 484, 349, radius: 53), width: 8,
            colors: [rgb(0xFFFFFF, 0.93), rgb(0xD5F9FF, 0.23), rgb(0xC6C2FF, 0.59)],
            from: CGPoint(x: 258, y: 725), to: CGPoint(x: 649, y: 380), on: context)
        rim(display, width: 5, colors: [rgb(0xC4E9FF, 0.63), rgb(0x121C50, 0.28)],
            from: CGPoint(x: 251, y: 686), to: CGPoint(x: 650, y: 409), on: context)
    }

    let base = rounded(170, 341, 566, 50, radius: 24)
    shade(base, colors: [rgb(0xE6F9FF, 0.96), rgb(0x92C7FA, 0.78), rgb(0x677FDB, 0.86)],
          from: CGPoint(x: 441, y: 391), to: CGPoint(x: 441, y: 341), on: context)
    if size >= 64 {
        rim(rounded(175, 346, 556, 40, radius: 19), width: 5,
            colors: [rgb(0xFFFFFF, 0.92), rgb(0xAED8FF, 0.32)],
            from: CGPoint(x: 439, y: 391), to: CGPoint(x: 439, y: 344), on: context)
    }
    arrow(start: 313, tip: 540, y: 591, colors: [rgb(0xFFFFFF), rgb(0xC0E7FF)], on: context)
    arrow(start: 540, tip: 313, y: 492, colors: [rgb(0xC2FFEF), rgb(0x6FE9E3)], on: context)

    let phone = rounded(601, 262, 249, 405, radius: 67)
    context.saveGState()
    context.setShadow(offset: CGSize(width: -7, height: -17), blur: 25, color: rgb(0x131141, 0.72))
    fill(phone, color: rgb(0x213474, 0.75), on: context)
    context.restoreGState()
    shade(phone, colors: [rgb(0xE3FFFC, 0.95), rgb(0x73D8F9, 0.62), rgb(0xAE98FE, 0.89)],
          from: CGPoint(x: 610, y: 645), to: CGPoint(x: 841, y: 270), on: context)
    let glass = rounded(635, 296, 181, 337, radius: 41)
    context.saveGState()
    context.addPath(glass)
    context.clip()
    wash(context, colors: [rgb(0x28597B, 0.86), rgb(0x244380, 0.89), rgb(0x493F93, 0.79)],
         from: CGPoint(x: 647, y: 623), to: CGPoint(x: 802, y: 306))
    glow(at: CGPoint(x: 800, y: 305), radius: 224, color: rgb(0xB5A2FF, 0.54), on: context)
    glow(at: CGPoint(x: 646, y: 645), radius: 195, color: rgb(0xB1FFFF, 0.34), on: context)
    context.restoreGState()
    if size >= 64 {
        rim(rounded(607, 268, 237, 393, radius: 62), width: 9,
            colors: [rgb(0xF3FFFF), rgb(0xA1E9FF, 0.35), rgb(0xE4BAFF, 0.90)],
            from: CGPoint(x: 622, y: 666), to: CGPoint(x: 837, y: 267), on: context)
        rim(glass, width: 5, colors: [rgb(0xD4FFFF, 0.73), rgb(0xC9B9FF, 0.41)],
            from: CGPoint(x: 638, y: 629), to: CGPoint(x: 807, y: 297), on: context)
        fill(rounded(700, 599, 51, 12, radius: 6), color: rgb(0xD9F7FF, 0.72), on: context)
    }

    return context.makeImage()
}

func renderDiskImageIcon(size: Int) -> CGImage? {
    guard let context = canvas(size: size) else { return nil }
    let lid = CGMutablePath()
    lid.move(to: CGPoint(x: 196, y: 371))
    lid.addCurve(to: CGPoint(x: 137, y: 465),
                 control1: CGPoint(x: 148, y: 371), control2: CGPoint(x: 117, y: 415))
    lid.addLine(to: CGPoint(x: 248, y: 720))
    lid.addQuadCurve(to: CGPoint(x: 322, y: 776), control: CGPoint(x: 271, y: 776))
    lid.addLine(to: CGPoint(x: 702, y: 776))
    lid.addQuadCurve(to: CGPoint(x: 776, y: 720), control: CGPoint(x: 753, y: 776))
    lid.addLine(to: CGPoint(x: 887, y: 465))
    lid.addCurve(to: CGPoint(x: 828, y: 371),
                 control1: CGPoint(x: 907, y: 415), control2: CGPoint(x: 876, y: 371))
    lid.closeSubpath()

    let face = rounded(119, 229, 786, 215, radius: 75)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -19), blur: 37, color: rgb(0x0A1640, 0.46))
    fill(face, color: rgb(0x232D5B), on: context)
    context.restoreGState()
    shade(face, colors: [rgb(0x6075BE), rgb(0x2C3F78), rgb(0x222850)],
          from: CGPoint(x: 254, y: 436), to: CGPoint(x: 741, y: 232), on: context)

    context.saveGState()
    context.addPath(lid)
    context.clip()
    wash(context, colors: [rgb(0x76C8EC), rgb(0x4D7CB6), rgb(0x6653B4)],
         from: CGPoint(x: 295, y: 764), to: CGPoint(x: 761, y: 383))
    glow(at: CGPoint(x: 284, y: 784), radius: 414, color: rgb(0xD7FCFF, 0.61), on: context)
    glow(at: CGPoint(x: 791, y: 388), radius: 395, color: rgb(0xC4A6FF, 0.74), on: context)
    context.restoreGState()

    if size >= 64 {
        rim(lid, width: 11, colors: [rgb(0xF1FFFF), rgb(0xCEF4FF, 0.48), rgb(0xD2BAFF, 0.79)],
            from: CGPoint(x: 306, y: 774), to: CGPoint(x: 787, y: 374), on: context)
        let seam = CGMutablePath()
        seam.move(to: CGPoint(x: 142, y: 448))
        seam.addQuadCurve(to: CGPoint(x: 205, y: 396), control: CGPoint(x: 151, y: 396))
        seam.addLine(to: CGPoint(x: 819, y: 396))
        seam.addQuadCurve(to: CGPoint(x: 882, y: 448), control: CGPoint(x: 874, y: 396))
        rim(seam, width: 6, colors: [rgb(0xEBFDFF, 0.65), rgb(0xCAD0FF, 0.30)],
            from: CGPoint(x: 162, y: 420), to: CGPoint(x: 872, y: 420), on: context)
    }

    let arrow = CGMutablePath()
    arrow.move(to: CGPoint(x: 512, y: 673))
    arrow.addLine(to: CGPoint(x: 512, y: 495))
    arrow.move(to: CGPoint(x: 434, y: 574))
    arrow.addLine(to: CGPoint(x: 512, y: 495))
    arrow.addLine(to: CGPoint(x: 590, y: 574))
    rim(arrow, width: 56, colors: [rgb(0xFFFFFF), rgb(0xD0F7FF)],
        from: CGPoint(x: 512, y: 698), to: CGPoint(x: 512, y: 469), on: context)

    shade(rounded(257, 292, 372, 32, radius: 16), colors: [rgb(0x182C58), rgb(0x395291)],
          from: CGPoint(x: 442, y: 324), to: CGPoint(x: 442, y: 292), on: context)
    let indicator = CGPath(ellipseIn: CGRect(x: 725, y: 288, width: 40, height: 40), transform: nil)
    if size >= 64 {
        glow(at: CGPoint(x: 745, y: 308), radius: 54, color: rgb(0x8EFFDF, 0.39), on: context)
    }
    fill(indicator, color: rgb(0x9AFFE7), on: context)
    return context.makeImage()
}

enum DrawingError: Error { case invalidOutput, renderFailed }

let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count == 1 || (arguments.count == 2 && arguments.last == "--disk-image") else {
    throw DrawingError.invalidOutput
}
let render = arguments.count == 1 ? renderAppIcon : renderDiskImageIcon
let output = URL(fileURLWithPath: arguments[0], isDirectory: true)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let filename = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        guard let image = render(points * scale),
              let destination = CGImageDestinationCreateWithURL(output.appending(path: filename) as CFURL,
                                                                 UTType.png.identifier as CFString, 1, nil) else {
            throw DrawingError.renderFailed
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw DrawingError.renderFailed }
    }
}
