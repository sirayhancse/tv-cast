import AppKit

// Draws a 1024x1024 TV app icon and writes it to the path given as the first argument.
let size: CGFloat = 1024
let img = NSImage(size: NSSize(width: size, height: size))
img.lockFocus()

func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
}

// Background squircle
let bgRect = NSRect(x: 100, y: 100, width: 824, height: 824)
let bg = NSBezierPath(roundedRect: bgRect, xRadius: 185, yRadius: 185)
NSGraphicsContext.saveGraphicsState()
let shadow = NSShadow()
shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
shadow.shadowOffset = NSSize(width: 0, height: -14)
shadow.shadowBlurRadius = 28
shadow.set()
color(90, 92, 245).setFill()
bg.fill()
NSGraphicsContext.restoreGraphicsState()
NSGradient(colors: [color(99, 102, 255), color(124, 58, 237), color(192, 38, 211)])!
    .draw(in: bg, angle: -50)

// Soft highlight
NSGradient(colors: [NSColor.white.withAlphaComponent(0.22), NSColor.white.withAlphaComponent(0)])!
    .draw(in: NSBezierPath(roundedRect: NSRect(x: 100, y: 512, width: 824, height: 412), xRadius: 185, yRadius: 185), angle: -90)

// Antenna
let antenna = NSBezierPath()
antenna.lineWidth = 26
antenna.lineCapStyle = .round
antenna.move(to: NSPoint(x: 512, y: 735)); antenna.line(to: NSPoint(x: 405, y: 830))
antenna.move(to: NSPoint(x: 512, y: 735)); antenna.line(to: NSPoint(x: 619, y: 830))
NSColor.white.setStroke()
antenna.stroke()
NSColor.white.setFill()
NSBezierPath(ovalIn: NSRect(x: 382, y: 808, width: 46, height: 46)).fill()
NSBezierPath(ovalIn: NSRect(x: 596, y: 808, width: 46, height: 46)).fill()

// Stand
let stand = NSBezierPath()
stand.move(to: NSPoint(x: 440, y: 300)); stand.line(to: NSPoint(x: 584, y: 300))
stand.line(to: NSPoint(x: 620, y: 230)); stand.line(to: NSPoint(x: 404, y: 230)); stand.close()
color(235, 233, 255).setFill()
stand.fill()
NSBezierPath(roundedRect: NSRect(x: 360, y: 205, width: 304, height: 40), xRadius: 20, yRadius: 20).fill()

// TV body
NSGraphicsContext.saveGraphicsState()
let s2 = NSShadow()
s2.shadowColor = NSColor.black.withAlphaComponent(0.3)
s2.shadowOffset = NSSize(width: 0, height: -10)
s2.shadowBlurRadius = 24
s2.set()
NSColor.white.setFill()
NSBezierPath(roundedRect: NSRect(x: 215, y: 285, width: 594, height: 460), xRadius: 64, yRadius: 64).fill()
NSGraphicsContext.restoreGraphicsState()

// Screen
let screen = NSBezierPath(roundedRect: NSRect(x: 255, y: 325, width: 514, height: 380), xRadius: 34, yRadius: 34)
NSGradient(colors: [color(30, 27, 75), color(49, 46, 129), color(67, 56, 202)])!.draw(in: screen, angle: 60)

// Screen glare
NSGraphicsContext.saveGraphicsState()
screen.addClip()
let glare = NSBezierPath()
glare.move(to: NSPoint(x: 255, y: 705)); glare.line(to: NSPoint(x: 500, y: 705))
glare.line(to: NSPoint(x: 330, y: 325)); glare.line(to: NSPoint(x: 255, y: 325)); glare.close()
NSColor.white.withAlphaComponent(0.07).setFill()
glare.fill()
NSGraphicsContext.restoreGraphicsState()

// Play triangle
let play = NSBezierPath()
play.move(to: NSPoint(x: 462, y: 425)); play.line(to: NSPoint(x: 462, y: 605)); play.line(to: NSPoint(x: 612, y: 515)); play.close()
play.lineJoinStyle = .round
play.lineWidth = 30
NSGraphicsContext.saveGraphicsState()
play.setClip()
NSGradient(colors: [color(244, 114, 182), color(251, 146, 60)])!.draw(in: play.bounds.insetBy(dx: -20, dy: -20), angle: -45)
NSGraphicsContext.restoreGraphicsState()
color(247, 130, 140).setStroke()
play.stroke()

img.unlockFocus()

let out = CommandLine.arguments[1]
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
