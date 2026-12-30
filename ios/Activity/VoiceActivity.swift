import ActivityKit
import SwiftUI
import WidgetKit

@main struct BunnyWidgets: WidgetBundle {
    var body: some Widget {
        VoiceActivity()
        VoiceControl()
    }
}

struct VoiceControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "BunnyMan.Talk") {
            ControlWidgetButton(action: TalkToBunnyMan()) {
                Label("Talk to Bunny Man", systemImage: "waveform")
            }
        }
        .displayName("Talk to Bunny Man")
        .description("Ask one question from the Lock Screen or Control Center.")
    }
}

struct VoiceActivity: Widget {
    typealias Context = ActivityViewContext<QuickActivity>

    @ViewBuilder private func control(_ context: Context) -> some View {
        if context.state == .review || context.state == .failed {
            Image(systemName: "arrow.up.right").foregroundStyle(.secondary)
        } else {
            Button(intent: StopQuickVoice(context.activityID)) {
                Image(systemName: "stop.fill").frame(width: 42, height: 42)
                    .background(.primary.opacity(0.1), in: Circle())
            }
            .buttonStyle(.plain).accessibilityLabel("End voice")
        }
    }

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: QuickActivity.self) { context in
            HStack(spacing: 14) {
                BunnyGlyph(ink: .primary).frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Bunny Man").font(.headline)
                    Text(context.state.rawValue).foregroundStyle(.secondary)
                }
                Spacer()
                control(context)
            }.padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    BunnyGlyph(ink: .white).frame(width: 36, height: 36)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.state.rawValue).font(.headline).padding(.top, 8)
                }
                DynamicIslandExpandedRegion(.trailing) { control(context) }
            } compactLeading: {
                BunnyGlyph(ink: .white).frame(width: 20, height: 20)
            } compactTrailing: {
                Image(systemName: context.state == .waiting ? "ellipsis" : "waveform")
            } minimal: {
                BunnyGlyph(ink: .white).frame(width: 20, height: 20)
            }
        }
    }
}
