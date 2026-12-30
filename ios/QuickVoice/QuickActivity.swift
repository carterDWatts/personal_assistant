import ActivityKit
import AppIntents

struct QuickActivity: ActivityAttributes {
    enum ContentState: String, Codable, Hashable {
        case listening = "Listening"
        case waiting = "Thinking"
        case answering = "Speaking"
        case review = "Open to review"
        case failed = "Couldn’t finish"
    }
}

@available(iOS 18, *)
struct TalkToBunnyMan: AudioRecordingIntent, LiveActivityIntent {
    static var title: LocalizedStringResource = "Talk to Bunny Man"
    static var description = IntentDescription("Listen for one question and speak the answer.")
    static var authenticationPolicy: IntentAuthenticationPolicy { .alwaysAllowed }

    @MainActor func perform() async throws -> some IntentResult {
        #if !ACTIVITY_EXTENSION
        try QuickVoice.shared.start()
        #endif
        return .result()
    }
}

struct StopQuickVoice: LiveActivityIntent {
    static var title: LocalizedStringResource = "Stop listening"
    static var isDiscoverable: Bool { false }
    static var authenticationPolicy: IntentAuthenticationPolicy { .alwaysAllowed }
    @Parameter(title: "Session") var session: String
    init() {}
    init(_ id: String) { session = id }

    @MainActor func perform() async throws -> some IntentResult {
        #if !ACTIVITY_EXTENSION
        if QuickVoice.shared.activityID == session { QuickVoice.shared.stop() }
        #endif
        return .result()
    }
}
