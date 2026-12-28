// Build the Dock master and both empty covers from the approved artwork.
// Usage: swift make-icon.swift <square master with Dock margins> <output directory>
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let source = URL(fileURLWithPath: CommandLine.arguments[1])
let output = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
let space = CGColorSpace(name: CGColorSpace.sRGB)!

guard let file = CGImageSourceCreateWithURL(source as CFURL, nil),
      let icon = CGImageSourceCreateImageAtIndex(file, 0, nil),
      icon.width == icon.height, icon.width >= 1024 else {
    fputs("Expected a square icon master of at least 1024 pixels\n", stderr)
    exit(1)
}

func save(_ canvas: CGContext, named name: String) throws {
    let url = output.appendingPathComponent(name + ".png")
    guard let image = canvas.makeImage(),
          let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { throw CocoaError(.fileWriteUnknown) }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
}

// The master has very faint transparency throughout the tile. macOS puts
// a white backing behind such icons. Keep the margins clear, the interior
// opaque and the edge antialiased, preserving straight RGB on each pixel.
func exportIcon() throws {
    let size = icon.width
    guard let canvas = CGContext(data: nil, width: size, height: size,
                                 bitsPerComponent: 8, bytesPerRow: size * 4, space: space,
                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
          let pixels = canvas.data?.assumingMemoryBound(to: UInt8.self) else {
        throw CocoaError(.fileWriteUnknown)
    }
    canvas.draw(icon, in: CGRect(x: 0, y: 0, width: size, height: size))
    for i in stride(from: 0, to: size * size * 4, by: 4) {
        let alpha = Int(pixels[i + 3])
        if alpha == 0 || alpha == 255 { continue }
        let normalized = max(0, min(255, (alpha - 32) * 255 / (224 - 32)))
        for channel in i..<(i + 3) {
            pixels[channel] = UInt8(clamping: (Int(pixels[channel]) * normalized + alpha / 2) / alpha)
        }
        pixels[i + 3] = UInt8(normalized)
    }
    try save(canvas, named: "AppIcon")
}

// The white mark occupies this part of the 1254 px master. The covers show
// just the mark on their existing black background, without a second tile.
let unit = CGFloat(icon.width) / 1254
let bounds = CGRect(x: 405 * unit, y: 217 * unit, width: 445 * unit, height: 794 * unit)
// A Core Graphics colour key requires an opaque source.
guard let symbol = icon.cropping(to: bounds.integral),
      let tile = CGContext(data: nil, width: symbol.width, height: symbol.height,
                           bitsPerComponent: 8, bytesPerRow: 0, space: space,
                           bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
    throw CocoaError(.fileReadCorruptFile)
}
tile.draw(symbol, in: CGRect(x: 0, y: 0, width: symbol.width, height: symbol.height))
guard let mark = tile.makeImage()?.copy(maskingColorComponents: [0, 48, 0, 48, 0, 48]) else {
    throw CocoaError(.fileReadCorruptFile)
}

func exportCover(_ name: String, width: Int, height: Int, markHeight: CGFloat) throws {
    guard let canvas = CGContext(data: nil, width: width, height: height,
                                 bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw CocoaError(.fileWriteUnknown)
    }
    canvas.setFillColor(CGColor(gray: 0, alpha: 1))
    canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let scale = markHeight / (786 * unit)
    let w = CGFloat(mark.width) * scale
    let h = CGFloat(mark.height) * scale
    canvas.interpolationQuality = .high
    canvas.draw(mark, in: CGRect(x: (CGFloat(width) - w) / 2, y: (CGFloat(height) - h) / 2,
                                 width: w, height: h))
    try save(canvas, named: name)
}

try exportIcon()
try exportCover("CardPlaceholder", width: 1536, height: 312, markHeight: 268)
try exportCover("HistoryPlaceholder", width: 480, height: 270, markHeight: 230)
