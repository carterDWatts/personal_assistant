import SwiftUI

struct Palette {
    #if os(iOS)
    let background = Color(uiColor: .systemBackground)
    let surface = Color(uiColor: .secondarySystemBackground)
    #else
    let background = Color(nsColor: .textBackgroundColor)
    let surface = Color(nsColor: .windowBackgroundColor)
    #endif
    let ink = Color.primary
    let muted = Color.secondary
    let line = Color.primary.opacity(0.14)
    let bubble = Color.primary.opacity(0.07)
    let accent = Color.blue
}

// Every placement uses the shared glyph; only the head moves while thinking.
struct Mark: View {
    let palette: Palette
    @Environment(\.colorScheme) private var scheme
    var lit = true
    var thinking = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !thinking || reduceMotion)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate
            let tilt = thinking && !reduceMotion ? sin(time * 1.3) * 4 : 0
            BunnyGlyph(lit: lit, headTilt: tilt, ink: scheme == .dark ? .white : .black.opacity(0.9))
        }
        .accessibilityHidden(true)
    }
}

struct ChatWelcome: View {
    let palette: Palette
    var body: some View {
        VStack(spacing: 16) {
            Mark(palette: palette).frame(width: 56, height: 56)
            Text("What’s on your mind?")
                .font(.title2.weight(.medium))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 54)
    }
}
