import Foundation
import AVFoundation

/// The engine as the phone sees it: commands in, the bridge event vocabulary out.
/// Events are the same payloads the Mac reads (history, ready, start, delta, replace, end, memory, map, status, error).
@MainActor protocol Transport: AnyObject {
    var events: AsyncStream<[String: Any]> { get }
    func connect(clear: Bool)
    func send(_ text: String, id: UUID, speech: Bool, model: String?, mode: String, notification: [String: String]?)
    func sendImages(_ text: String, id: UUID, model: String?, images: [String])
    func setMeetingContext(_ text: String?)
    func stop()
    func receivedReply()
    func continueMorning(after turn: String, speech: Bool)
    func foreground(_ active: Bool)
    func close()
    /// Connection setup for the host. Credentials go only through these, never through send.
    func clientRequest(_ action: String, _ args: [String: Any]) async throws -> [String: Any]
    func imageURL(_ id: String) async throws -> URL
    func reminderRequest(_ action: String, _ args: [String: Any]) async throws -> [String: Any]
    func importPart(_ args: [String: Any]) async throws
    func imports() async throws -> [[String: Any]]
    func connections() async throws -> [[String: Any]]
    func startConnection(provider: String, grant: String?) async throws -> (intent: String, url: URL?)
    func connectionState(intent: String) async throws -> (state: String, error: String?)
    func connectToken(provider: String, token: String) async throws -> String
    func removeConnection(provider: String, grant: String?) async throws
}

extension Transport {
    func imageURL(_ id: String) async throws -> URL {
        let result = try await clientRequest("image", ["operation": "get", "id": id])
        guard let value = result["url"] as? String, let url = URL(string: value), url.scheme == "https" else { throw ImageError.invalid }
        return url
    }

    func receivedReply() {}
    func continueMorning(after turn: String, speech: Bool) {}
}

func isoDate(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
}

/// Answers from a script, so the interface can be built and used before the relay exists.
@MainActor final class MockTransport: Transport {
    let events: AsyncStream<[String: Any]>
    private let yieldEvent: ([String: Any]) -> Void
    private var reply: Task<Void, Never>?
    private var turn = 0
    private var history: [[String: Any]] = []
    private var samplePhotos: [String: URL] = [:]
    func imageURL(_ id: String) async throws -> URL {
        guard let url = samplePhotos[id] else { throw ImageError.invalid }
        return url
    }
    private var sampleEmailState = "draft"
    private var watchSubmission: String?
    private var watchBusy = false
    private var watchEvents: [[String: Any]] = []
    private var eventCursor = 0
    private var sampleVoice = "michael"

    private func emit(_ event: [String: Any]) {
        yieldEvent(event)
        guard let id = event["turn_id"] as? String, id == watchSubmission else { return }
        eventCursor += 1
        watchEvents.append(["cursor": eventCursor, "turn_id": id, "payload": event])
        if watchEvents.count > 64 { watchEvents.removeFirst() }
    }

    func clientRequest(_ action: String, _ args: [String: Any]) async throws -> [String: Any] {
        switch action {
        case "image":
            guard args["operation"] as? String == "upload", let id = args["id"] as? String,
                  let jpeg = args["data"] as? String, let url = URL(string: "data:image/jpeg;base64," + jpeg)
            else { throw ImageError.invalid }
            samplePhotos[id] = url
            return ["id": id]
        case "bootstrap":
            let rows = history.enumerated().map { index, row in row.merging(["id": index + 1]) { _, id in id } }
            var snapshot: [String: Any] = ["history": rows, "cursor": eventCursor, "capabilities": ["speech": !ProcessInfo.processInfo.arguments.contains("--speech-unavailable")]]
            if watchBusy { snapshot["active_turn"] = ["turn_id": watchSubmission ?? ""] }
            return snapshot
        case "submit":
            guard let text = args["text"] as? String, let raw = args["client_message_id"] as? String,
                  let id = UUID(uuidString: raw) else { throw ConnectionFailure("Invalid message.") }
            if watchSubmission != raw {
                watchSubmission = raw; watchBusy = true
                sampleVoice = args["voice"] as? String ?? "michael"
                send(text, id: id, speech: args["speech"] as? Bool == true, model: nil, mode: "talk", notification: nil)
            }
            return ["turn_id": raw]
        case "events":
            let after = args["after"] as? Int ?? 0
            return ["events": watchEvents.filter { ($0["cursor"] as? Int ?? 0) > after }]
        case "cancel":
            if watchBusy, args["turn_id"] as? String == watchSubmission { stop() }
            return [:]
        default: break
        }
        let notice: [String: Any] = ["id": 900, "role": "assistant", "content": "Your report is ready.", "created_at": isoDate(Date()), "payload": ["reference": ["kind": "notice", "id": "sample"]]]
        if action == "money" {
            let added: [[String: Any]] = (linked["plaid"] ?? []).enumerated().map { index, _ in
                ["institution": "Connected sample bank \(index + 1)", "transactions_status": "NOT_READY"]
            }
            return ["accounts": [["id": "sample", "name": "Sample checking", "mask": "0000", "type": "depository", "currency": "USD", "balance": "1250.25", "active": true]],
                    "connections": [["institution": "Sample bank", "bank_updated_at": isoDate(Date()), "transactions_status": "HISTORICAL_UPDATE_COMPLETE", "last_error": "UNAVAILABLE"]] + added]
        }
        if action == "inbox" { return ["messages": [notice]] }
        if action == "inbox_open" {
            var selected = notice; selected["id"] = 901
            selected["payload"] = ["reference": ["kind": "notice", "id": "sample"], "inbox_source_id": "900"]
            history.append(selected)
            return ["message": selected]
        }
        if action == "inbox_cancel" { history.removeAll { ($0["id"] as? Int) == 901 }; return ["cancelled": true] }
        guard action == "email" else { throw ConnectionFailure("Unavailable in preview.") }
        if args["operation"] as? String == "approve" { sampleEmailState = "sent" }
        if args["operation"] as? String == "discard" { sampleEmailState = "discarded" }
        let row: [String: Any] = ["id": "sample-draft", "version": 1, "content_hash": "sample", "state": sampleEmailState,
            "payload": ["from": "me@example.com", "to": ["alex@example.com"], "cc": [], "bcc": [],
                        "subject": "Friday coffee", "body": "Hi Alex,\n\nFriday morning works for me. Does 10:00 suit you?\n\nThanks!"]]
        return args["operation"] as? String == "list" ? ["drafts": sampleEmailState == "discarded" ? [] : [row]] : row
    }
    private static let answers = [
        "Morning. Nothing is on the calendar until the afternoon, so the dentist call is the one thing worth doing before lunch.",
        "That fits. I’ll keep it in the plan for today, and I can bring it up again tomorrow if it slips.",
        "I don’t know that yet. Tell me when it comes up and I’ll keep track of it.",
    ]

    init() {
        var continuation: AsyncStream<[String: Any]>.Continuation!
        events = AsyncStream { continuation = $0 }
        let yield = continuation!
        yieldEvent = { yield.yield($0) }
        if ProcessInfo.processInfo.arguments.contains("--sample") {
            let yesterday = Date().addingTimeInterval(-86_400)
            history = [["role": "user", "content": "Car is in the garage on level two.", "created_at": isoDate(yesterday)],
                       ["role": "assistant", "content": "Got it, level two. I’ll remember that.", "created_at": isoDate(yesterday)],
                       ["role": "user", "content": "What should I get done before lunch?", "created_at": isoDate(Date())],
                       ["role": "assistant", "content": ProcessInfo.processInfo.environment["SAMPLE_REPLY"] ?? Self.answers[0], "created_at": isoDate(Date())]]
            if let data = ProcessInfo.processInfo.environment["SAMPLE_REPLY_PNG"] {
                samplePhotos["preview"] = URL(string: "data:image/png;base64," + data)
                history[history.count - 1]["payload"] = ["images": ["preview"]]
            }
            if ProcessInfo.processInfo.arguments.contains("--scroll-stress") {
                history = (0..<50).map { index in
                    ["role": index.isMultiple(of: 2) ? "user" : "assistant",
                     "content": "Earlier message \(index). " + String(repeating: "A conversation with varying message heights. ", count: index % 7 + 1),
                     "created_at": isoDate(yesterday)]
                }
            }
        }
    }

    func connect(clear: Bool) {
        if ProcessInfo.processInfo.arguments.contains("--offline-check") {
            emit(["type": "status", "text": "Offline"]); return
        }
        if clear { history = []; samplePhotos.removeAll() }
        emit(["type": "history", "messages": history])
        emit(["type": "status", "text": "Connecting…"])
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self else { return }
            emit(["type": "capabilities", "speech": !ProcessInfo.processInfo.arguments.contains("--speech-unavailable")])
            emit(["type": "ready"])
            emit(map())
            if ProcessInfo.processInfo.arguments.contains("--connection") {
                let provider = ProcessInfo.processInfo.arguments.contains("--connection-unconfigured") ? "notion" : "google"
                emit(["type": "connection_required", "action": provider + "_connect", "message": "This service needs to be connected on this host."])
            }
        }
    }

    func sendImages(_ text: String, id: UUID, model: String?, images: [String]) {
        send(text, id: id, speech: false, model: model, mode: "talk", notification: nil)
        history[history.count - 1]["payload"] = ["images": images]
        emit(["type": "images_saved", "images": images])
    }

    func send(_ text: String, id: UUID, speech: Bool, model: String?, mode: String, notification: [String: String]?) {
        if mode == "talk" { history.append(["role": "user", "content": text, "created_at": isoDate(Date())]) }
        reply?.cancel()
        let isEmail = text.lowercased().contains("email")
        let answer = ProcessInfo.processInfo.arguments.contains("--scroll-stress")
            ? String(repeating: "This longer reply should stay visible as it streams.\n\n", count: 8) + "Latest reply ends here."
            : isEmail ? "I’ve prepared the email for your review." : Self.answers[turn % Self.answers.count]
        turn += 1
        let turnID = id.uuidString.lowercased()
        emit(["type": "submitted", "turn_id": turnID, "speech": speech, "client_message_id": id.uuidString])
        reply = Task { [weak self] in
            guard let self else { return }
            emit(["type": "start", "turn_id": turnID])
            try? await Task.sleep(for: .milliseconds(ProcessInfo.processInfo.arguments.contains("--slow-reply-check") ? 4000 : 700))
            if text.lowercased().contains("calendar") && (linked["google"] ?? []).isEmpty {
                emit(["type": "connection_required", "action": "google_connect", "message": "This service needs to be connected on this host."])
            }
            if isEmail { emit(["type": "email_draft", "draft_id": "sample-draft"]) }
            var spoken = ""
            for word in answer.split(separator: " ") {
                if Task.isCancelled { break }
                let piece = (spoken.isEmpty ? "" : " ") + word
                spoken += piece
                emit(["type": "delta", "text": piece])
                try? await Task.sleep(for: .milliseconds(45))
            }
            if !Task.isCancelled { emit(["type": "replace", "text": spoken]) }
            if speech, turnID == watchSubmission {
                if let url = Bundle.main.url(forResource: "voice-" + sampleVoice, withExtension: "m4a"),
                   let audio = try? Data(contentsOf: url), !Task.isCancelled {
                    emit(["type": "speech", "turn_id": turnID, "seq": 1, "text": spoken,
                          "url": "data:audio/mp4;base64," + audio.base64EncodedString()])
                }
                emit(["type": "speech_end", "turn_id": turnID, "status": "success"])
            } else if speech {
                var rest = spoken, seq = 0
                while let chunk = nextSpeechChunk(&rest, flush: true), !Task.isCancelled {
                    seq += 1
                    if let file = await Self.render(chunk) {
                        emit(["type": "speech", "turn_id": turnID, "seq": seq, "url": file.absoluteString, "text": chunk])
                    }
                }
                emit(["type": "speech_end", "turn_id": turnID, "status": "success"])
            }
            watchBusy = false
            history.append(["role": "assistant", "content": spoken, "created_at": isoDate(Date()), "payload": ["email_drafts": isEmail ? ["sample-draft"] : []]])
            if mode == "talk", ProcessInfo.processInfo.arguments.contains("--morning-pause"), !Task.isCancelled {
                emit(["type": "morning_pause", "turn_id": turnID])
            }
            emit(["type": "end", "turn_id": turnID])
            emit(["type": "ready"])
            emit(map())
        }
    }

    func continueMorning(after turn: String, speech: Bool) {
        send("", id: UUID(), speech: speech, model: nil, mode: "morning_continue", notification: nil)
    }

    func stop() { reply?.cancel() }
    func foreground(_ active: Bool) {}
    func close() { reply?.cancel() }

    private var linked: [String: [String]] = [:]

    func connections() async throws -> [[String: Any]] {
        IntegrationCatalog.providers.map { definition in
            let provider = definition.id
            return ["id": provider, "kind": definition.auth,
             "configured": !(provider == "notion" && ProcessInfo.processInfo.arguments.contains("--connection-unconfigured")),
             "state": (linked[provider] ?? []).isEmpty ? "absent" : "connected", "grants": linked[provider] ?? [],
             "account": (linked[provider] ?? []).isEmpty ? nil : "sample account"] as [String: Any]
        }
    }

    func startConnection(provider: String, grant: String?) async throws -> (intent: String, url: URL?) {
        if ProcessInfo.processInfo.arguments.contains("--connection-failure") { throw MockError("Google sign-in failed.") }
        try await Task.sleep(for: .seconds(1))
        linked[provider, default: []].append(grant ?? provider)
        emit(["type": "connections", "providers": try await connections()])
        return ("sample", nil)
    }

    func connectionState(intent: String) async throws -> (state: String, error: String?) { ("connected", nil) }

    func connectToken(provider: String, token: String) async throws -> String {
        try await Task.sleep(for: .seconds(1))
        guard token.count > 8 else { throw MockError("That token was not accepted.") }
        linked[provider] = [provider]
        emit(["type": "connections", "providers": try await connections()])
        return "sample account"
    }

    func removeConnection(provider: String, grant: String?) async throws {
        linked[provider] = nil
        emit(["type": "connections", "providers": try await connections()])
    }

    /// Stands in for the host's synthesizer by writing one chunk to a file the way the host will serve one.
    private static func render(_ text: String) async -> URL? {
        await withCheckedContinuation { continuation in
            let synthesizer = AVSpeechSynthesizer()
            let utterance = AVSpeechUtterance(string: text)
            utterance.voice = LiveVoice.voice
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
            var file: AVAudioFile?
            var resumed = false
            synthesizer.write(utterance) { buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                if pcm.frameLength == 0 {
                    if !resumed { resumed = true; continuation.resume(returning: file == nil ? nil : url) }
                    return
                }
                if file == nil { file = try? AVAudioFile(forWriting: url, settings: pcm.format.settings) }
                try? file?.write(from: pcm)
            }
            _ = synthesizer
        }
    }

    private func map() -> [String: Any] {
        if let json = ProcessInfo.processInfo.environment["SAMPLE_DAY"],
           let day = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] {
            return day.merging(["type": "map"]) { _, type in type }
        }
        return ["type": "map",
         "plans": [["item": "Call the dentist about Thursday", "status": "planned"],
                   ["item": "Walk before it gets hot", "status": "done"],
                   ["item": "Look over the phone client", "status": "proposed"]],
         "questions": 1, "pending": 0, "errors": 0]
    }
}

struct MockError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

@MainActor extension Transport {
    func sendImages(_ text: String, id: UUID, model: String?, images: [String]) { send(text, id: id, speech: false, model: model, mode: "talk", notification: nil) }
    func clientRequest(_ action: String, _ args: [String: Any]) async throws -> [String: Any] { throw ConnectionFailure("Unavailable in preview.") }
    func reminderRequest(_ action: String, _ args: [String: Any]) async throws -> [String: Any] { throw ConnectionFailure("Reminders are unavailable in preview.") }
    func importPart(_ args: [String: Any]) async throws { throw ConnectionFailure("Imports are unavailable in preview.") }
    func imports() async throws -> [[String: Any]] { [] }
}

@MainActor extension Transport { func setMeetingContext(_ text: String?) {} }
