import SwiftUI

// Remove the white backing when compositing the painted layer over the app material.
private let flowerBed: NSImage = {
    guard let image = NSImage(named: "FlowerBed"),
          let bitmap = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
          let cutout = bitmap.copy(maskingColorComponents: [245, 255, 245, 255, 245, 255]) else {
        return NSImage(named: "FlowerBed") ?? NSImage()
    }
    return NSImage(cgImage: cutout, size: image.size)
}()

// The flowers stay still while the bunny looks around.
struct CornerGrowth: View {
    let palette: Palette
    var thinking = false
    var body: some View {
        GeometryReader { geo in
            let size = min(geo.size.width, geo.size.height)
            ZStack(alignment: .topLeading) {
                Mark(palette: palette, thinking: thinking)
                    .frame(width: size * 0.55, height: size * 0.55)
                    .offset(x: size * 0.22, y: size * 0.237)
                Image(nsImage: flowerBed).resizable().aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
            }.frame(width: size, height: size)
        }.aspectRatio(1, contentMode: .fit)
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}
