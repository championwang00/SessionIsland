import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: swift generate_icon.swift <output_iconset_dir>\n", stderr)
    exit(1)
}

let outputDir = CommandLine.arguments[1]
try? FileManager.default.createDirectory(atPath: outputDir, withIntermediateDirectories: true)

let specs: [(name: String, size: Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

func renderIcon(size: Int) -> Data? {
    let s = CGFloat(size)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )
    guard let rep else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    guard let ctx = NSGraphicsContext.current?.cgContext else {
        NSGraphicsContext.restoreGraphicsState()
        return nil
    }

    let rect = CGRect(x: 0, y: 0, width: s, height: s)
    let inset = s * 0.08
    let cardRect = rect.insetBy(dx: inset, dy: inset)
    let cardRadius = s * 0.22

    // 背景深邃渐变圆角矩形
    let cardPath = CGPath(roundedRect: cardRect, cornerWidth: cardRadius, cornerHeight: cardRadius, transform: nil)
    ctx.saveGState()
    ctx.addPath(cardPath)
    ctx.clip()

    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bgColors = [
        CGColor(red: 0.13, green: 0.15, blue: 0.22, alpha: 1.0),
        CGColor(red: 0.05, green: 0.06, blue: 0.09, alpha: 1.0)
    ] as CFArray
    if let grad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            grad,
            start: CGPoint(x: s * 0.5, y: s),
            end: CGPoint(x: s * 0.5, y: 0),
            options: []
        )
    }

    // 顶部微光光晕
    let glowColors = [
        CGColor(red: 0.24, green: 0.72, blue: 0.98, alpha: 0.28),
        CGColor(red: 0.24, green: 0.72, blue: 0.98, alpha: 0.0)
    ] as CFArray
    if let glow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0]) {
        ctx.drawRadialGradient(
            glow,
            startCenter: CGPoint(x: s * 0.5, y: s * 0.78),
            startRadius: 0,
            endCenter: CGPoint(x: s * 0.5, y: s * 0.78),
            endRadius: s * 0.45,
            options: []
        )
    }
    ctx.restoreGState()

    // 外边框高光
    ctx.saveGState()
    ctx.addPath(cardPath)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.18))
    ctx.setLineWidth(max(1.0, s * 0.014))
    ctx.strokePath()
    ctx.restoreGState()

    // 中央偏上黑色灵动岛胶囊
    let pillW = s * 0.60
    let pillH = s * 0.22
    let pillRect = CGRect(
        x: (s - pillW) / 2.0,
        y: s * 0.53,
        width: pillW,
        height: pillH
    )
    let pillPath = CGPath(roundedRect: pillRect, cornerWidth: pillH / 2.0, cornerHeight: pillH / 2.0, transform: nil)
    ctx.saveGState()
    ctx.addPath(pillPath)
    ctx.setFillColor(CGColor(red: 0.01, green: 0.01, blue: 0.02, alpha: 1.0))
    ctx.fillPath()
    ctx.addPath(pillPath)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.24))
    ctx.setLineWidth(max(1.0, s * 0.012))
    ctx.strokePath()
    ctx.restoreGState()

    // 灵动岛内状态指示点（绿、蓝、紫）
    let dotR = pillH * 0.22
    let dotY = pillRect.midY
    let dots: [(CGFloat, CGColor)] = [
        (pillRect.minX + pillW * 0.22, CGColor(red: 0.22, green: 0.88, blue: 0.58, alpha: 1.0)),
        (pillRect.minX + pillW * 0.50, CGColor(red: 0.35, green: 0.68, blue: 1.0, alpha: 1.0)),
        (pillRect.minX + pillW * 0.78, CGColor(red: 0.55, green: 0.48, blue: 1.0, alpha: 1.0))
    ]
    for (cx, color) in dots {
        ctx.saveGState()
        ctx.setFillColor(color)
        ctx.fillEllipse(in: CGRect(x: cx - dotR, y: dotY - dotR, width: dotR * 2, height: dotR * 2))
        ctx.restoreGState()
    }

    // 下方两条优雅的 Session 卡片剪影
    let rowW = s * 0.56
    let rowH = s * 0.095
    for i in 0..<2 {
        let yPos = s * (0.34 - CGFloat(i) * 0.14)
        let rowRect = CGRect(x: (s - rowW) / 2.0, y: yPos, width: rowW, height: rowH)
        let rowPath = CGPath(roundedRect: rowRect, cornerWidth: rowH * 0.38, cornerHeight: rowH * 0.38, transform: nil)
        ctx.saveGState()
        ctx.addPath(rowPath)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: i == 0 ? 0.14 : 0.08))
        ctx.fillPath()
        ctx.restoreGState()
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

for spec in specs {
    if let data = renderIcon(size: spec.size) {
        let path = (outputDir as NSString).appendingPathComponent(spec.name)
        try? data.write(to: URL(fileURLWithPath: path))
    }
}
