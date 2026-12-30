// Clip an image to a rounded square and write it as PNG.
// Usage: round_icon.swift INPUT OUTPUT PIXELS RADIUS

import AppKit

let args = CommandLine.arguments
guard args.count == 5,
      let source = NSImage(contentsOfFile: args[1]),
      let size = Int(args[3]),
      let radius = Double(args[4]) else {
    FileHandle.standardError.write("usage: round_icon.swift INPUT OUTPUT PIXELS RADIUS\n".data(using: .utf8)!)
    exit(1)
}

let dim = CGFloat(size)
guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
) else { exit(1) }

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
NSGraphicsContext.current?.imageInterpolation = .high
let rect = NSRect(x: 0, y: 0, width: dim, height: dim)
NSBezierPath(roundedRect: rect, xRadius: CGFloat(radius), yRadius: CGFloat(radius)).addClip()
source.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
NSGraphicsContext.restoreGraphicsState()

guard let png = rep.representation(using: .png, properties: [:]) else { exit(1) }
try! png.write(to: URL(fileURLWithPath: args[2]))
