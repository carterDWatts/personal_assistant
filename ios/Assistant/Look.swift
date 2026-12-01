import SwiftUI
import UIKit

// Remove the white backing when compositing the painted layer over the app material.
private let flowerBed: UIImage = {
    guard let image = UIImage(named: "FlowerBed"), let bitmap = image.cgImage,
          let cutout = bitmap.copy(maskingColorComponents: [245, 255, 245, 255, 245, 255]) else {
        return UIImage(named: "FlowerBed") ?? UIImage()
    }
    return UIImage(cgImage: cutout, scale: image.scale, orientation: image.imageOrientation)
}()

// The flowers stay still while the mark looks around.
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
                Image(uiImage: flowerBed).resizable().aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
            }.frame(width: size, height: size)
        }.aspectRatio(1, contentMode: .fit)
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct SquareButton: ButtonStyle {
    let palette: Palette
    var prominent = false
    var size: CGFloat = 44
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.medium))
            .frame(minWidth: size, minHeight: size)
            .foregroundStyle(prominent ? Color.white : palette.ink)
            .background(prominent ? palette.accent : palette.surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(palette.line, lineWidth: 0.7))
            .opacity(configuration.isPressed ? 0.7 : enabled ? 1 : 0.4)
    }
}
