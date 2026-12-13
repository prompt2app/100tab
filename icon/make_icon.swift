import AppKit
let size = 1024.0
let img = NSImage(size: NSSize(width: size, height: size))
img.lockFocus()
let rect = NSRect(x: 100, y: 100, width: 824, height: 824)
let bg = NSBezierPath(roundedRect: rect, xRadius: 185, yRadius: 185)
NSGradient(starting: NSColor(red: 0.22, green: 0.24, blue: 0.28, alpha: 1), ending: NSColor(red: 0.10, green: 0.11, blue: 0.13, alpha: 1))!.draw(in: bg, angle: -90)
func win(_ r: NSRect, _ c: NSColor, _ a: CGFloat) {
    let p = NSBezierPath(roundedRect: r, xRadius: 40, yRadius: 40)
    c.withAlphaComponent(a).setFill(); p.fill()
    NSColor.white.withAlphaComponent(0.9).setStroke(); p.lineWidth = 14; p.stroke()
}
win(NSRect(x: 230, y: 380, width: 400, height: 300), NSColor(red: 0.45, green: 0.47, blue: 0.52, alpha: 1), 1)
win(NSRect(x: 400, y: 260, width: 400, height: 300), NSColor(red: 0.16, green: 0.52, blue: 0.98, alpha: 1), 1)
// 箭头
let a = NSBezierPath()
a.move(to: NSPoint(x: 520, y: 410)); a.line(to: NSPoint(x: 680, y: 410))
a.move(to: NSPoint(x: 630, y: 460)); a.line(to: NSPoint(x: 680, y: 410)); a.line(to: NSPoint(x: 630, y: 360))
NSColor.white.setStroke(); a.lineWidth = 34; a.lineCapStyle = .round; a.lineJoinStyle = .round; a.stroke()
img.unlockFocus()
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
