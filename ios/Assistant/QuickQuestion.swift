import AppIntents
import Foundation

/// No chat bootstrap is kept, no assistant history enters the question, and
/// only events for this exact request may produce a spoken reply.
@MainActor final class QuickQuestion {
    struct Answer {
        let text: String
        let unlock: Bool
    }
    typealias Request = (String, [String: Any]) async throws -> [String: Any]
    private let request: Request
    private let disconnect: () -> Void

    init(request: @escaping Request, disconnect: @escaping () -> Void = {}) {
        self.request = request
        self.disconnect = disconnect
    }

    convenience init() {
        let relay = RelayTransport()
        self.init(request: relay.clientRequest, disconnect: relay.disconnectRequests)
    }

    func ask(_ question: String, schedule: Bool, voice: String? = nil,
             play: ((URL, String) -> Void)? = nil) async throws -> Answer {
        defer { disconnect() }
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...1200).contains(text.count) else { throw AccountError("Try a shorter question.") }
        let boot = try await request("bootstrap", [:])
        try Task.checkCancellation()
        let caps = boot["capabilities"] as? [String: Any]
        guard caps?["quick_voice"] as? Bool == true, (boot["host"] as? [String: Any])?["online"] as? Bool == true,
              var cursor = RelayTransport.cursorValue(boot["cursor"]) else {
            throw AccountError("I can’t reach my lock screen service right now.")
        }
        let speak = play != nil && caps?["speech"] as? Bool == true
        var args: [String: Any] = ["text": text, "mode": schedule ? "quick_schedule" : "quick",
                                   "speech": speak, "client_message_id": UUID().uuidString.lowercased()]
        if speak, let voice, !voice.isEmpty { args["voice"] = voice }
        let receipt = try await request("submit", args)
        guard let turn = receipt["turn_id"] as? String else { throw AccountError("I couldn’t confirm delivery.") }
        var ended = false, speechEnded = !speak
        var answer: Answer?
        let deadline = ContinuousClock.now.advanced(by: .seconds(35))
        defer {
            if !ended && Task.isCancelled {
                Task { [request, disconnect] in
                    _ = try? await request("cancel", ["turn_id": turn])
                    disconnect()
                }
            }
        }
        repeat {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw AccountError("The reply timed out.") }
            let page = try await request("events", ["after": cursor, "wait": true, "turn_id": turn])
            try Task.checkCancellation()
            for event in page["events"] as? [[String: Any]] ?? [] {
                guard let next = RelayTransport.cursorValue(event["cursor"]), next > cursor else { continue }
                cursor = next
                guard event["turn_id"] as? String == turn, let body = event["payload"] as? [String: Any] else { continue }
                switch body["type"] as? String {
                case "quick_result":
                    if let text = body["text"] as? String, let unlock = body["unlock"] as? Bool {
                        answer = Answer(text: text, unlock: unlock)
                    }
                case "speech" where speak:
                    if let raw = body["url"] as? String, let url = URL(string: raw), url.scheme == "https" || raw.hasPrefix("data:audio/") {
                        play?(url, body["text"] as? String ?? "")
                    }
                case "speech_end": speechEnded = true
                case "end":
                    guard body["status"] as? String == "completed" else { throw AccountError("I couldn’t finish that.") }
                    ended = true
                case "error": throw AccountError("I couldn’t answer just now.")
                default: break
                }
            }
            if !ended || !speechEnded, page["has_more"] as? Bool != true { try await Task.sleep(for: .milliseconds(100)) }
        } while !ended || !speechEnded
        guard let answer else { throw AccountError("I didn’t get an answer.") }
        return answer
    }
}

@available(iOS 18, *)
struct VoiceShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: TalkToBunnyMan(), phrases: ["Talk to \(.applicationName)"],
                    shortTitle: "Talk to Bunny Man", systemImageName: "waveform")
        AppShortcut(intent: AskBunnyMan(), phrases: ["Ask \(.applicationName)"],
                    shortTitle: "Ask Bunny Man", systemImageName: "text.bubble")
    }
}

/// Also works as the second step of a shortcut after Dictate Text.
@available(iOS 18, *)
struct AskBunnyMan: AppIntent {
    static var title: LocalizedStringResource = "Ask Bunny Man"
    static var authenticationPolicy: IntentAuthenticationPolicy { .alwaysAllowed }

    @Parameter(title: "Question", requestValueDialog: "What would you like to ask?")
    var question: String

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let text = try await QuickVoice.shared.ask(question)
        return .result(value: text, dialog: "\(text)")
    }
}
