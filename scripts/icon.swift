import AppKit

let target = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
for point in [16,32,128,256,512] {
    for scale in [1,2] {
        let px = point * scale
        let buffer = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let canvas = NSGraphicsContext(bitmapImageRep: buffer)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = canvas
        let c = canvas.cgContext
        c.scaleBy(x: CGFloat(px)/1024, y: CGFloat(px)/1024)
        let rect = NSRect(x: 84,y: 84,width: 856,height: 856)
        let base = NSBezierPath(roundedRect: rect, xRadius: 196, yRadius: 196)
        c.saveGState()
        c.setShadow(offset: CGSize(width: 0,height: -14), blur: 28, color: NSColor.black.withAlphaComponent(0.28).cgColor)
        NSColor.black.setFill()
        base.fill()
        c.restoreGState()
        NSGradient(starting: NSColor(srgbRed: 0.10,green: 0.76,blue: 0.65,alpha: 1),
                   ending: NSColor(srgbRed: 0.01,green: 0.24,blue: 0.27,alpha: 1))!.draw(in: base, angle: -60)
        let shield = NSBezierPath()
        shield.move(to: NSPoint(x: 512,y: 810))
        shield.line(to: NSPoint(x: 783,y: 708))
        shield.line(to: NSPoint(x: 783,y: 520))
        shield.curve(to: NSPoint(x: 512,y: 213),controlPoint1: NSPoint(x: 783,y: 365),controlPoint2: NSPoint(x: 658,y: 275))
        shield.curve(to: NSPoint(x: 241,y: 520),controlPoint1: NSPoint(x: 366,y: 275),controlPoint2: NSPoint(x: 241,y: 365))
        shield.line(to: NSPoint(x: 241,y: 708))
        shield.close()
        shield.lineWidth = 48
        shield.lineJoinStyle = .round
        NSColor.white.setStroke()
        shield.stroke()
        let cursor = NSBezierPath()
        cursor.move(to: NSPoint(x: 376,y: 615))
        cursor.line(to: NSPoint(x: 492,y: 533))
        cursor.line(to: NSPoint(x: 376,y: 451))
        cursor.move(to: NSPoint(x: 539,y: 449))
        cursor.line(to: NSPoint(x: 650,y: 449))
        cursor.lineWidth = 56
        cursor.lineCapStyle = .round
        cursor.lineJoinStyle = .round
        cursor.stroke()
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(point)x\(point)" + (scale == 2 ? "@2x" : "") + ".png"
        try buffer.representation(using: .png, properties: [:])!.write(to: target.appendingPathComponent(name))
    }
}
