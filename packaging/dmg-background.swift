// Build-time only: renders the release DMG's Finder background.
// Usage: dmg-background OUTPUT.png SCALE  (640x300 points; Finder draws the icons centered at x=160/480, y≈115)
import AppKit

let arguments = CommandLine.arguments
guard arguments.count == 3, let scale = Double(arguments[2]), scale >= 1 else {
    FileHandle.standardError.write("usage: dmg-background OUTPUT.png SCALE\n".data(using: .utf8)!)
    exit(2)
}
let size = NSSize(width: 640, height: 300)
let pixelsWide = Int(size.width * scale), pixelsHigh = Int(size.height * scale)
guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixelsWide, pixelsHigh: pixelsHigh,
                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { exit(1) }
rep.size = size
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

// Finder draws icon labels in dark text, so the background stays light.
let top = NSColor(srgbRed: 0.98, green: 0.97, blue: 0.95, alpha: 1)
let bottom = NSColor(srgbRed: 0.93, green: 0.92, blue: 0.90, alpha: 1)
NSGradient(starting: top, ending: bottom)?.draw(in: NSRect(origin: .zero, size: size), angle: -90)

// Arrow between the icons (AppKit's origin is bottom-left: 185 from the bottom is 115 from the top).
let arrowY: CGFloat = 185, arrowStart: CGFloat = 250, arrowEnd: CGFloat = 390
let ink = NSColor(srgbRed: 0.45, green: 0.43, blue: 0.40, alpha: 0.85)
ink.setStroke()
let shaft = NSBezierPath()
shaft.lineWidth = 5
shaft.lineCapStyle = .round
shaft.move(to: NSPoint(x: arrowStart, y: arrowY))
shaft.line(to: NSPoint(x: arrowEnd - 6, y: arrowY))
shaft.stroke()
ink.setFill()
let head = NSBezierPath()
head.move(to: NSPoint(x: arrowEnd + 8, y: arrowY))
head.line(to: NSPoint(x: arrowEnd - 14, y: arrowY + 16))
head.line(to: NSPoint(x: arrowEnd - 14, y: arrowY - 16))
head.close()
head.fill()

let paragraph = NSMutableParagraphStyle()
paragraph.alignment = .center
func centered(_ text: String, y: CGFloat, font: NSFont, color: NSColor) {
    let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
    NSAttributedString(string: text, attributes: attributes).draw(in: NSRect(x: 0, y: y, width: size.width, height: 30))
}
centered("Drag Roster to Applications to install", y: 58, font: .systemFont(ofSize: 17, weight: .semibold),
         color: NSColor(srgbRed: 0.25, green: 0.24, blue: 0.22, alpha: 1))
centered("Then open it from Applications — it lives in the menu bar.", y: 34, font: .systemFont(ofSize: 12),
         color: NSColor(srgbRed: 0.45, green: 0.43, blue: 0.40, alpha: 1))

NSGraphicsContext.restoreGraphicsState()
guard let png = rep.representation(using: .png, properties: [:]) else { exit(1) }
try png.write(to: URL(fileURLWithPath: arguments[1]))
