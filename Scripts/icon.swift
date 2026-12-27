import AppKit
let size = 1024
let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
let background = NSBezierPath(roundedRect: NSRect(x: 32, y: 32, width: 960, height: 960), xRadius: 215, yRadius: 215)
NSGradient(colors: [NSColor(calibratedRed: 0.19, green: 0.43, blue: 0.82, alpha: 1), NSColor(calibratedRed: 0.39, green: 0.18, blue: 0.67, alpha: 1)])!.draw(in: background, angle: 40)
NSColor.black.setFill()
NSBezierPath(roundedRect: NSRect(x: 122, y: 356, width: 780, height: 312), xRadius: 156, yRadius: 156).fill()
NSColor.white.setFill()
for (index, height) in [92, 154, 212, 154, 92].enumerated() {
    let x = 340 + index * 72
    let y = 512 - height / 2
    NSBezierPath(roundedRect: NSRect(x: x, y: y, width: 35, height: height), xRadius: 17, yRadius: 17).fill()
}
NSGraphicsContext.restoreGraphicsState()
let png = bitmap.representation(using: .png, properties: [:])!
try png.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
