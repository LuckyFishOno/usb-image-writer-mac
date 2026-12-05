// Renders resources/AppIcon.icns. Run: bash tools/make-icon.sh
import AppKit

let size: CGFloat = 1024
let image = NSImage(size: NSSize(width: size, height: size))
image.lockFocus()
let rect = NSRect(x: 100, y: 100, width: 824, height: 824)
let shape = NSBezierPath(roundedRect: rect, xRadius: 185, yRadius: 185)
NSGraphicsContext.current?.saveGraphicsState()
let shadow = NSShadow()
shadow.shadowBlurRadius = 24
shadow.shadowOffset = NSSize(width: 0, height: -10)
shadow.shadowColor = NSColor.black.withAlphaComponent(0.18)
shadow.set()
NSColor.white.setFill()
shape.fill()
NSGraphicsContext.current?.restoreGraphicsState()
NSGradient(
  starting: NSColor(calibratedRed: 0.98, green: 0.98, blue: 1, alpha: 1),
  ending: NSColor(calibratedRed: 0.90, green: 0.93, blue: 0.98, alpha: 1)
)!.draw(in: shape, angle: -90)
NSColor(calibratedWhite: 0.82, alpha: 1).setStroke()
shape.lineWidth = 4
shape.stroke()

let blue = NSColor(calibratedRed: 0.0, green: 0.48, blue: 1.0, alpha: 1)
/// USB stick: connector + body
let connector = NSBezierPath(roundedRect: NSRect(x: 422, y: 640, width: 180, height: 150), xRadius: 18, yRadius: 18)
NSColor(calibratedWhite: 0.72, alpha: 1).setFill()
connector.fill()
NSColor.white.setFill()
NSBezierPath(rect: NSRect(x: 462, y: 712, width: 36, height: 36)).fill()
NSBezierPath(rect: NSRect(x: 526, y: 712, width: 36, height: 36)).fill()
let body = NSBezierPath(roundedRect: NSRect(x: 382, y: 250, width: 260, height: 410), xRadius: 46, yRadius: 46)
blue.setFill()
body.fill()
/// Down arrow on the body
let arrow = NSBezierPath()
arrow.move(to: NSPoint(x: 512, y: 330))
arrow.line(to: NSPoint(x: 432, y: 430))
arrow.line(to: NSPoint(x: 482, y: 430))
arrow.line(to: NSPoint(x: 482, y: 560))
arrow.line(to: NSPoint(x: 542, y: 560))
arrow.line(to: NSPoint(x: 542, y: 430))
arrow.line(to: NSPoint(x: 592, y: 430))
arrow.close()
NSColor.white.setFill()
arrow.fill()
image.unlockFocus()

let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
