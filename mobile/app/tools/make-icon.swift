import AppKit
// swiftc tools/make-icon.swift -o /tmp/make-icon && /tmp/make-icon rgba.png; then flatten to no alpha
// (sips -s format jpeg … then -s format png) into VoiceOperator/Assets.xcassets/AppIcon.appiconset/icon-1024.png.
// Voice Operator's phone icon: the menu bar's megaphone, magenta on deep indigo.
let size = 1024.0
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024, bitsPerSample: 8, samplesPerPixel: 4,
                           hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let top = NSColor(srgbRed: 0.16, green: 0.10, blue: 0.36, alpha: 1)
let bottom = NSColor(srgbRed: 0.06, green: 0.04, blue: 0.16, alpha: 1)
NSGradient(starting: top, ending: bottom)!.draw(in: NSRect(x: 0, y: 0, width: size, height: size), angle: -90)
let magenta = NSColor(srgbRed: 1.0, green: 0.18, blue: 0.78, alpha: 1)
let config = NSImage.SymbolConfiguration(pointSize: 560, weight: .semibold)
    .applying(NSImage.SymbolConfiguration(paletteColors: [magenta]))
let symbol = NSImage(systemSymbolName: "megaphone.fill", accessibilityDescription: nil)!.withSymbolConfiguration(config)!
let s = symbol.size
symbol.draw(in: NSRect(x: (size - s.width) / 2, y: (size - s.height) / 2, width: s.width, height: s.height))
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
