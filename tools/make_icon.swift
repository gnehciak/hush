import Cocoa

// White speech bubble on a slate tile.
let size = 1024
let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
    NSGradient(starting: NSColor(srgbRed: 0.36, green: 0.39, blue: 0.46, alpha: 1),
               ending: NSColor(srgbRed: 0.18, green: 0.19, blue: 0.23, alpha: 1))?.draw(in: tile, angle: -90)
    NSColor.white.setFill()
    let bubble = NSBezierPath(roundedRect: NSRect(x: 262, y: 400, width: 500, height: 340), xRadius: 150, yRadius: 150)
    bubble.fill()
    let tail = NSBezierPath()
    tail.move(to: NSPoint(x: 340, y: 440))
    tail.line(to: NSPoint(x: 300, y: 300))
    tail.line(to: NSPoint(x: 460, y: 410))
    tail.close()
    tail.fill()
    return true
}
let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
