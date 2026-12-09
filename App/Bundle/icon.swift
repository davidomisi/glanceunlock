// Writes the app icon as an Icon Composer document (AppIcon.icon): a graphite gradient fill and
// two transparent layers, the pale arc and the warm dot. A look, and the thing looked at. The
// system adds the shape, glass and shadow. Paths only: no SF Symbol (Apple's licence keeps those
// out of app icons), no font, no committed image.
// Input: the .icon directory to fill. Run by bundle.sh: swift icon.swift build/AppIcon.icon
import AppKit

let directory = URL(fileURLWithPath: CommandLine.arguments[1])
let assets = directory.appendingPathComponent("Assets")
try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)

// One 1024 px transparent layer; `draw` works in points of the 1024 grid.
func layer(_ draw: () -> Void) -> Data {
  let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024, bitsPerSample: 8,
                                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                bytesPerRow: 0, bitsPerPixel: 0)!
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
  draw()
  NSGraphicsContext.restoreGraphicsState()
  return bitmap.representation(using: .png, properties: [:])!
}

// The arc: the upper edge of an eye, or the top of a lens.
try layer {
  let arc = NSBezierPath()
  arc.appendArc(withCenter: NSPoint(x: 512, y: 372), radius: 300, startAngle: 40, endAngle: 140)
  arc.lineWidth = 60
  arc.lineCapStyle = .round
  NSColor(deviceWhite: 0.93, alpha: 1).setStroke()
  arc.stroke()
}.write(to: assets.appendingPathComponent("arc.png"))

// The dot: the one accent, the red of an infrared emitter.
try layer {
  NSColor(deviceRed: 1.0, green: 0.2, blue: 0.24, alpha: 1).setFill()
  NSBezierPath(ovalIn: NSRect(x: 512 - 94, y: 432 - 94, width: 188, height: 188)).fill()
}.write(to: assets.appendingPathComponent("dot.png"))

// Light and dark share the graphite; the dark appearance goes one step deeper.
let json = """
{
  "fill": { "linear-gradient": ["srgb:0.20000,0.20000,0.20000,1.00000", "srgb:0.10000,0.10000,0.10000,1.00000"] },
  "fill-specializations": [
    { "appearance": "dark", "value": { "linear-gradient": ["srgb:0.14000,0.14000,0.14000,1.00000", "srgb:0.05000,0.05000,0.05000,1.00000"] } }
  ],
  "groups": [
    {
      "layers": [
        { "name": "dot", "image-name": "dot.png", "glass": true },
        { "name": "arc", "image-name": "arc.png", "glass": true }
      ],
      "shadow": { "kind": "neutral", "opacity": 0.5 },
      "translucency": { "enabled": true, "value": 0.4 }
    }
  ],
  "supported-platforms": { "squares": "shared" }
}
"""
try json.write(to: directory.appendingPathComponent("icon.json"), atomically: true, encoding: .utf8)
