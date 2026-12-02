import WidgetKit
import SwiftUI

private struct MarkEntry: TimelineEntry { let date = Date() }

private struct MarkProvider: TimelineProvider {
    func placeholder(in context: Context) -> MarkEntry { MarkEntry() }
    func getSnapshot(in context: Context, completion: @escaping (MarkEntry) -> Void) { completion(MarkEntry()) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<MarkEntry>) -> Void) {
        completion(Timeline(entries: [MarkEntry()], policy: .never))
    }
}

private struct FaceMark: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var rendering

    var mark: some View {
        Group {
            if rendering == .fullColor { BunnyGlyph(ink: .primary) }
            else { Color.primary.mask(BunnyGlyph()).aspectRatio(1, contentMode: .fit).widgetAccentable() }
        }
    }

    var body: some View {
        Group {
            switch family {
            case .accessoryRectangular:
                HStack(spacing: 6) {
                    mark.frame(width: 32, height: 32)
                    Text("Bunny Man").font(.headline)
                }.frame(maxWidth: .infinity, alignment: .leading)
            case .accessoryCorner:
                mark.widgetLabel { Text("Bunny Man") }
            default:
                mark.padding(2)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Talk to Bunny Man")
        .widgetURL(URL(string: "bunnyman-watch://talk"))
        .containerBackground(.clear, for: .widget)
    }
}

@main struct BunnyComplication: Widget {
    let kind = "BunnyManLauncher"
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: MarkProvider()) { _ in FaceMark() }
            .configurationDisplayName("Bunny Man")
            .description("Start a voice conversation.")
            .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryRectangular])
    }
}
