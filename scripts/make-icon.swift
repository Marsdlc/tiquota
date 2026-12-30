// 生成应用图标的各个尺寸。用法：swift scripts/make-icon.swift <输出目录.iconset>
import AppKit

let output = URL(filePath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

func draw(_ pixels: Int) -> Data {
    let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let unit = CGFloat(pixels) / 1024
    func rounded(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, _ radius: CGFloat) -> NSBezierPath {
        NSBezierPath(
            roundedRect: NSRect(x: x * unit, y: y * unit, width: width * unit, height: height * unit),
            xRadius: radius * unit, yRadius: radius * unit)
    }
    let base = rounded(100, 100, 824, 824, 185)
    NSGradient(starting: NSColor(white: 0.99, alpha: 1), ending: NSColor(white: 0.88, alpha: 1))!.draw(in: base, angle: -90)
    // 与菜单栏图标相同的两条进度
    for (y, fill, color) in [(556.0, 0.78, NSColor(srgbRed: 0.93, green: 0.54, blue: 0, alpha: 1)), (356, 0.36, NSColor(white: 0.18, alpha: 1))] {
        NSColor(white: 0, alpha: 0.12).setFill()
        rounded(242, y, 540, 112, 56).fill()
        color.setFill()
        rounded(242, y, 540 * fill, 112, 56).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    return bitmap.representation(using: .png, properties: [:])!
}

for size in [16, 32, 128, 256, 512] {
    try draw(size).write(to: output.appending(path: "icon_\(size)x\(size).png"))
    try draw(size * 2).write(to: output.appending(path: "icon_\(size)x\(size)@2x.png"))
}
