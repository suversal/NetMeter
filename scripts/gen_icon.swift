import AppKit
import CoreGraphics
import Foundation

// 生成 1024x1024 原生圆角图标并缩放输出整套 AppIcon.iconset（并支持 --icns 直接封装标准 Apple ICNS 容器）
guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: gen_icon <output.iconset> [fallback.icns]\n", stderr)
    exit(1)
}
let outDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let directIcnsPath: String? = CommandLine.arguments.count >= 3 ? CommandLine.arguments[2] : nil
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

func renderIconBitmap(pixelSize: Int) -> Data? {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    guard let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else {
        NSGraphicsContext.restoreGraphicsState()
        return nil
    }
    NSGraphicsContext.current = nsCtx
    let cg = nsCtx.cgContext
    let s = CGFloat(pixelSize) / 1024.0
    cg.scaleBy(x: s, y: s)

    let colorSpace = CGColorSpaceCreateDeviceRGB()

    // 1. macOS 标准圆角矩形底座（留出标准四周呼吸边距）
    let iconRect = CGRect(x: 96, y: 96, width: 832, height: 832)
    let cornerRadius: CGFloat = 186
    let bgPath = CGPath(roundedRect: iconRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    // 柔和投影
    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -18), blur: 36, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.42))
    cg.addPath(bgPath)
    cg.setFillColor(CGColor(red: 0.06, green: 0.09, blue: 0.16, alpha: 1.0))
    cg.fillPath()
    cg.restoreGState()

    // 裁剪到圆角方形内部
    cg.saveGState()
    cg.addPath(bgPath)
    cg.clip()

    // 深色高级渐变底（深海蓝黑 -> 午夜石板蓝）
    if let bgGrad = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            CGColor(red: 0.11, green: 0.16, blue: 0.27, alpha: 1.0),
            CGColor(red: 0.06, green: 0.09, blue: 0.16, alpha: 1.0),
            CGColor(red: 0.04, green: 0.06, blue: 0.11, alpha: 1.0),
        ] as CFArray,
        locations: [0.0, 0.55, 1.0]
    ) {
        cg.drawLinearGradient(
            bgGrad,
            start: CGPoint(x: 200, y: 928),
            end: CGPoint(x: 824, y: 96),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
    }

    // 左上暖橙氛围辉光 + 右下冰蓝氛围辉光
    if let orangeGlow = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            CGColor(red: 1.0, green: 0.56, blue: 0.05, alpha: 0.24),
            CGColor(red: 1.0, green: 0.42, blue: 0.0, alpha: 0.0),
        ] as CFArray,
        locations: [0.0, 1.0]
    ) {
        cg.drawRadialGradient(
            orangeGlow,
            startCenter: CGPoint(x: 340, y: 690),
            startRadius: 10,
            endCenter: CGPoint(x: 340, y: 690),
            endRadius: 380,
            options: []
        )
    }

    if let blueGlow = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            CGColor(red: 0.04, green: 0.52, blue: 1.0, alpha: 0.26),
            CGColor(red: 0.35, green: 0.78, blue: 0.98, alpha: 0.0),
        ] as CFArray,
        locations: [0.0, 1.0]
    ) {
        cg.drawRadialGradient(
            blueGlow,
            startCenter: CGPoint(x: 684, y: 334),
            startRadius: 10,
            endCenter: CGPoint(x: 684, y: 334),
            endRadius: 380,
            options: []
        )
    }

    // 微妙仪表盘网格横线
    cg.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.045))
    cg.setLineWidth(3)
    for y in stride(from: 232, through: 792, by: 112) {
        cg.move(to: CGPoint(x: 150, y: CGFloat(y)))
        cg.addLine(to: CGPoint(x: 874, y: CGFloat(y)))
    }
    cg.strokePath()

    // 2. 构造圆润箭头路径函数
    func makeUpArrowPath(centerX: CGFloat, bottomY: CGFloat, topY: CGFloat) -> CGPath {
        let p = CGMutablePath()
        let shaftHalf: CGFloat = 46
        let headHalf: CGFloat = 128
        let headBaseY: CGFloat = topY - 155

        p.move(to: CGPoint(x: centerX, y: topY))
        p.addLine(to: CGPoint(x: centerX + headHalf, y: headBaseY))
        p.addLine(to: CGPoint(x: centerX + shaftHalf, y: headBaseY))
        p.addLine(to: CGPoint(x: centerX + shaftHalf, y: bottomY))
        p.addLine(to: CGPoint(x: centerX - shaftHalf, y: bottomY))
        p.addLine(to: CGPoint(x: centerX - shaftHalf, y: headBaseY))
        p.addLine(to: CGPoint(x: centerX - headHalf, y: headBaseY))
        p.closeSubpath()
        return p.copy(strokingWithWidth: 26, lineCap: .round, lineJoin: .round, miterLimit: 4)
    }

    func fillRoundedUpArrow(centerX: CGFloat, bottomY: CGFloat, topY: CGFloat, colors: [CGColor], shadowColor: CGColor) {
        let p = CGMutablePath()
        let shaftHalf: CGFloat = 44
        let headHalf: CGFloat = 122
        let headBaseY: CGFloat = topY - 152

        p.move(to: CGPoint(x: centerX, y: topY))
        p.addLine(to: CGPoint(x: centerX + headHalf, y: headBaseY))
        p.addLine(to: CGPoint(x: centerX + shaftHalf, y: headBaseY))
        p.addLine(to: CGPoint(x: centerX + shaftHalf, y: bottomY))
        p.addLine(to: CGPoint(x: centerX - shaftHalf, y: bottomY))
        p.addLine(to: CGPoint(x: centerX - shaftHalf, y: headBaseY))
        p.addLine(to: CGPoint(x: centerX - headHalf, y: headBaseY))
        p.closeSubpath()

        let outline = makeUpArrowPath(centerX: centerX, bottomY: bottomY, topY: topY)

        cg.saveGState()
        cg.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: shadowColor)
        cg.addPath(p)
        cg.addPath(outline)
        cg.setFillColor(colors[0])
        cg.fillPath()
        cg.restoreGState()

        cg.saveGState()
        cg.addPath(p)
        cg.addPath(outline)
        cg.clip()
        if let grad = CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: [0.0, 1.0]) {
            cg.drawLinearGradient(
                grad,
                start: CGPoint(x: centerX, y: topY + 20),
                end: CGPoint(x: centerX, y: bottomY - 20),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
        cg.restoreGState()
    }

    func fillRoundedDownArrow(centerX: CGFloat, bottomY: CGFloat, topY: CGFloat, colors: [CGColor], shadowColor: CGColor) {
        cg.saveGState()
        cg.translateBy(x: centerX, y: (bottomY + topY) / 2.0)
        cg.scaleBy(x: 1, y: -1)
        cg.translateBy(x: -centerX, y: -(bottomY + topY) / 2.0)
        fillRoundedUpArrow(centerX: centerX, bottomY: bottomY, topY: topY, colors: colors.reversed(), shadowColor: shadowColor)
        cg.restoreGState()
    }

    // 左侧：上行箭头（橙色渐变 #FFB340 -> #FF6B00）
    fillRoundedUpArrow(
        centerX: 382,
        bottomY: 280,
        topY: 760,
        colors: [
            CGColor(red: 1.0, green: 0.69, blue: 0.20, alpha: 1.0),
            CGColor(red: 1.0, green: 0.42, blue: 0.0, alpha: 1.0),
        ],
        shadowColor: CGColor(red: 1.0, green: 0.45, blue: 0.0, alpha: 0.45)
    )

    // 右侧：下行箭头（蓝青渐变 #5AC8FA -> #0A84FF）
    fillRoundedDownArrow(
        centerX: 642,
        bottomY: 264,
        topY: 744,
        colors: [
            CGColor(red: 0.353, green: 0.784, blue: 0.980, alpha: 1.0),
            CGColor(red: 0.039, green: 0.518, blue: 1.0, alpha: 1.0),
        ],
        shadowColor: CGColor(red: 0.04, green: 0.52, blue: 1.0, alpha: 0.45)
    )

    // 玻璃内高光描边
    cg.addPath(bgPath)
    cg.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.16))
    cg.setLineWidth(6)
    cg.strokePath()

    cg.restoreGState()
    NSGraphicsContext.restoreGraphicsState()

    return rep.representation(using: .png, properties: [:])
}

let specs: [(name: String, ostype: String, px: Int)] = [
    ("icon_16x16.png", "icp4", 16),
    ("icon_16x16@2x.png", "ic11", 32),
    ("icon_32x32.png", "icp5", 32),
    ("icon_32x32@2x.png", "ic12", 64),
    ("icon_128x128.png", "ic07", 128),
    ("icon_128x128@2x.png", "ic13", 256),
    ("icon_256x256.png", "ic08", 256),
    ("icon_256x256@2x.png", "ic14", 512),
    ("icon_512x512.png", "ic09", 512),
    ("icon_512x512@2x.png", "ic10", 1024),
]

var icnsChunks = Data()
for item in specs {
    guard let png = renderIconBitmap(pixelSize: item.px) else {
        fputs("Failed rendering \(item.name)\n", stderr)
        exit(1)
    }
    try png.write(to: outDir.appendingPathComponent(item.name))

    // 同时准备标准 Apple ICNS PNG 子块，供沙箱内 iconutil 受限环境无缝回退
    if let typeBytes = item.ostype.data(using: .ascii), typeBytes.count == 4 {
        var chunkLen = UInt32(8 + png.count).bigEndian
        icnsChunks.append(typeBytes)
        icnsChunks.append(Data(bytes: &chunkLen, count: 4))
        icnsChunks.append(png)
    }
}

if let icnsOut = directIcnsPath {
    var icnsData = Data()
    icnsData.append("icns".data(using: .ascii)!)
    var totalLen = UInt32(8 + icnsChunks.count).bigEndian
    icnsData.append(Data(bytes: &totalLen, count: 4))
    icnsData.append(icnsChunks)
    try icnsData.write(to: URL(fileURLWithPath: icnsOut))
}
