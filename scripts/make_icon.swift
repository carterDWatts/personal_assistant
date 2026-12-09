// Render the shared iPhone and watch artwork and package the macOS iconset.
import SwiftUI

@main struct MakeIcon {
    @MainActor static func render(_ scheme: ColorScheme, to url: URL) throws {
        let bunny = scheme == .dark ? BunnyGlyph(ink: .white) : BunnyGlyph()
        let masterRenderer = ImageRenderer(content: bunny
            .frame(width: 1024, height: 1024)
            .background(scheme == .dark ? Color(white: 0.10) : .white)
            .environment(\.colorScheme, scheme))
        masterRenderer.scale = 1
        // iOS requires no alpha channel, even when every rendered pixel is opaque.
        guard let rendered = masterRenderer.cgImage,
              let context = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            fatalError("Could not render shared app artwork")
        }
        context.draw(rendered, in: CGRect(x: 0, y: 0, width: 1024, height: 1024))
        guard let masterImage = context.makeImage(),
              let masterPNG = NSBitmapImageRep(cgImage: masterImage).representation(using: .png, properties: [:]) else {
            fatalError("Could not render shared app artwork")
        }
        try masterPNG.write(to: url)
    }

    @MainActor static func main() throws {
        let input = URL(fileURLWithPath: CommandLine.arguments[2])
        if CommandLine.arguments[1] == "--render" {
            try render(.light, to: input.appendingPathComponent("AppIcon.png"))
            try render(.dark, to: input.appendingPathComponent("AppIcon-dark.png"))
            return
        }
        let out = URL(fileURLWithPath: CommandLine.arguments[1])
        guard let source = NSImage(contentsOf: input) else { fatalError("Missing shared app icon") }
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let sizes = [("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32), ("icon_32x32@2x", 64), ("icon_128x128", 128),
                     ("icon_128x128@2x", 256), ("icon_256x256", 256), ("icon_256x256@2x", 512), ("icon_512x512", 512), ("icon_512x512@2x", 1024)]
        for (name, pixels) in sizes {
            let size = CGFloat(pixels)
            let artwork = Image(nsImage: source)
                .resizable()
                .scaledToFit()
                .frame(width: size * 0.8, height: size * 0.8)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.16))
                .padding(size * 0.1)
                .environment(\.colorScheme, .light)
            let renderer = ImageRenderer(content: artwork)
            renderer.scale = 1
            guard let image = renderer.cgImage,
                  let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                fatalError("Could not render icon")
            }
            try png.write(to: out.appendingPathComponent(name + ".png"))
        }
    }
}
