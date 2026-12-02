import Foundation

/// The watch owns the microphone and speaker. The phone recognizes its input and relays only
/// this conversation's generated audio back over the same paired link.
@MainActor final class WatchVoiceConversation {
    let id: String
    var onPlaybackInterrupted: ((Int) -> Void)?
    private let relay: Transport
    private let recognition = LiveVoice()
    private var cursor: Int64 = 0
    private var turn: String?
    private var work: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var followUp = VoiceTurn()
    private var generation = 0
    private var lastPacket = 0
    private var lastSeen = Date()
    private var stopped = false
    private var failure: String?
    private var clips: [(data: Data, text: String)] = []
    private var offset = 0

    init(id: String, relay: Transport) {
        self.id = id; self.relay = relay
        recognition.onSpeech = { [weak self] in self?.takeFloor() }
        recognition.onUtterance = { [weak self] in self?.heard($0) }
        recognition.onError = { [weak self] in self?.fail($0) }
    }

    func start(dictation: String? = nil) async throws {
        if dictation == nil { try recognition.beginWatchInput() }
        let boot = try await relay.clientRequest("bootstrap", [:])
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        guard (boot["capabilities"] as? [String: Any])?["speech"] as? Bool == true else {
            throw AccountError("My usual voice is unavailable right now.")
        }
        if (boot["host"] as? [String: Any])?["online"] as? Bool == false { throw AccountError("Bunny Man’s server is offline.") }
        cursor = RelayTransport.cursorValue(boot["cursor"]) ?? 0
        lastSeen = Date()
        if let dictation { submit(dictation, messageID: id.lowercased()) }
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self else { return }
                if Date().timeIntervalSince(self.lastSeen) > 12 { self.fail("The watch connection ended. Tap Talk to reconnect."); return }
            }
        }
    }

    private func takeFloor() {
        generation += 1
        clips.removeAll(); offset = 0
        if recognition.speaking { onPlaybackInterrupted?(generation) }
        recognition.watchFinishedPlaying()
    }

    private func heard(_ text: String) {
        guard !stopped else { return }
        if work != nil {
            followUp.queue(text)
            if let turn, followUp.interrupt(busy: true) { cancel(turn) }
        } else { submit(text) }
    }

    private func cancel(_ id: String) {
        Task { [relay] in _ = try? await relay.clientRequest("cancel", ["turn_id": id]) }
    }

    private func submit(_ text: String, messageID: String = UUID().uuidString.lowercased()) {
        let version = generation
        work = Task {
            do {
                var args: [String: Any] = ["text": text, "mode": "talk", "client_message_id": messageID, "speech": true]
                if let model = UserDefaults.standard.string(forKey: "assistantModel"), !model.isEmpty { args["model"] = model }
                if let voice = UserDefaults.standard.string(forKey: "hostedVoice"), !voice.isEmpty { args["voice"] = voice }
                let receipt = try await relay.clientRequest("submit", args)
                try Task.checkCancellation()
                guard let id = receipt["turn_id"] as? String else { throw AccountError("I couldn’t confirm delivery.") }
                turn = id
                if followUp.pending != nil, followUp.interrupt(busy: true) { cancel(id) }
                try await receive(turn: id, version: version)
                try Task.checkCancellation()
                turn = nil; work = nil
                if let next = followUp.ready() { submit(next) }
            } catch {
                if !Task.isCancelled { fail(error.localizedDescription) }
            }
        }
    }

    private func receive(turn: String, version: Int) async throws {
        var ended = false, speechEnded = false
        var lastEvent = Date()
        repeat {
            try Task.checkCancellation()
            let page = try await relay.clientRequest("events", ["after": cursor, "wait": true])
            try Task.checkCancellation()
            for event in page["events"] as? [[String: Any]] ?? [] {
                guard let next = RelayTransport.cursorValue(event["cursor"]), next > cursor else { continue }
                cursor = next
                guard event["turn_id"] as? String == turn, let body = event["payload"] as? [String: Any] else { continue }
                lastEvent = Date()
                switch body["type"] as? String {
                case "speech" where version == generation:
                    while clips.count >= 2 && version == generation { try await Task.sleep(for: .milliseconds(80)) }
                    guard version == generation, let raw = body["url"] as? String, let url = URL(string: raw) else { break }
                    let data = try await HostedClip.bytes(at: url)
                    try Task.checkCancellation()
                    if version == generation { clips.append((data, body["text"] as? String ?? "")) }
                case "speech_end":
                    speechEnded = true
                    if body["status"] as? String == "error", version == generation { throw AccountError("My voice couldn’t play that reply.") }
                case "end":
                    ended = true
                    if let status = body["status"] as? String, status != "completed" {
                        if status == "failed" && version == generation { throw AccountError("The reply didn’t finish. Try again.") }
                        speechEnded = true
                    }
                case "error" where version == generation:
                    throw AccountError(body["message"] as? String ?? "The reply didn’t come through.")
                default: break
                }
            }
            if Date().timeIntervalSince(lastEvent) > 120 { throw AccountError("The reply timed out. Your conversation is saved.") }
            if !ended || (!speechEnded && version == generation), page["has_more"] as? Bool != true {
                try await Task.sleep(for: .milliseconds(90))
            }
        } while !ended || (!speechEnded && version == generation)
    }

    func exchange(_ message: [String: Any]) throws -> [String: Any] {
        if let failure { throw AccountError(failure) }
        guard !stopped, Date().timeIntervalSince(lastSeen) < 12,
              let seq = message["seq"] as? Int, seq == lastPacket + 1,
              let bytes = message["pcm"] as? Data else { throw AccountError("The watch audio connection was interrupted. Tap Talk to reconnect.") }
        lastPacket = seq; lastSeen = Date()
        if message["interrupt"] as? Bool == true {
            takeFloor()
            if let turn, followUp.interrupt(busy: true) { cancel(turn) }
        }
        if message["playing"] as? Bool != true { recognition.watchFinishedPlaying() }
        if !bytes.isEmpty { try recognition.feedWatchInput(bytes) }
        var reply: [String: Any] = ["generation": generation, "partial": String(recognition.transcript.suffix(320)), "thinking": work != nil]
        if message["canPlay"] as? Bool == true, let clip = clips.first {
            let end = min(clip.data.count, offset + WristAudio.packetLimit)
            reply["audio"] = clip.data.subdata(in: offset..<end)
            reply["complete"] = end == clip.data.count
            offset = end
            if end == clip.data.count {
                if recognition.active { recognition.watchWillPlay(clip.text) }
                clips.removeFirst(); offset = 0
            }
        }
        reply["finished"] = work == nil && clips.isEmpty
        return reply
    }

    private func fail(_ reason: String) { failure = reason; stop() }

    func stop() {
        guard !stopped else { return }
        stopped = true
        watchdog?.cancel(); work?.cancel()
        clips.removeAll(); followUp.discardPending()
        recognition.stop()
    }
}
