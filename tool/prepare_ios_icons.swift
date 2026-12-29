// Run in the disposable iOS build checkout before asset catalog compilation.
// App Store icons require RGB PNGs. Preserve catalog names and pixel sizes.
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let catalog = URL(fileURLWithPath: "ios/Runner/Assets.xcassets/AppIcon.appiconset")
let files = try FileManager.default.contentsOfDirectory(at: catalog, includingPropertiesForKeys: nil)
let icons = files.filter { $0.pathExtension.lowercased() == "png" }
guard !icons.isEmpty else { fatalError("Missing Runner app icons") }
for file in icons {
    guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
          let rgb = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: image.width, height: image.height,
                                  bitsPerComponent: 8, bytesPerRow: 0, space: rgb,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { fatalError("Cannot read \(file.lastPathComponent)") }
    let bounds = CGRect(x: 0, y: 0, width: CGFloat(image.width), height: CGFloat(image.height))
    context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
    context.fill(bounds)
    context.draw(image, in: bounds)
    let data = NSMutableData()
    guard let output = context.makeImage(),
          let destination = CGImageDestinationCreateWithData(
            data as CFMutableData, UTType.png.identifier as CFString, 1, nil)
    else { fatalError("Cannot encode \(file.lastPathComponent)") }
    CGImageDestinationAddImage(destination, output, nil)
    guard CGImageDestinationFinalize(destination) else { fatalError("PNG encoding failed") }
    try (data as Data).write(to: file, options: .atomic)
}
