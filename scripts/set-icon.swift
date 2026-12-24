// Usage: swift set-icon.swift mark.svg Some.app
// Gives the app its mark as a custom icon. macOS puts a plate behind every
// other kind. codesign refuses an app that already has such an icon, so sign
// first.
import AppKit

let arguments = CommandLine.arguments
guard arguments.count == 3, let mark = NSImage(contentsOfFile: arguments[1]) else {
    fatalError("Usage: set-icon.swift mark.svg Some.app")
}
// Drawn once in full size: a shadow does not shrink with the picture.
let side = 1024
guard let picture = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
) else { fatalError("The icon could not be drawn") }
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: picture)
// Just enough to find a white mark on a white page.
let shadow = NSShadow()
shadow.shadowColor = NSColor(white: 0, alpha: 0.3)
shadow.shadowBlurRadius = 24
shadow.shadowOffset = NSSize(width: 0, height: -6)
shadow.set()
mark.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
NSGraphicsContext.current?.flushGraphics()
let icon = NSImage(size: picture.size)
icon.addRepresentation(picture)
guard NSWorkspace.shared.setIcon(icon, forFile: arguments[2]) else { fatalError("The icon could not be set") }
