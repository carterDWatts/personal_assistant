import Foundation

struct WristReplyError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

/// The paired phone and the independent watch use the same turn, cancellation and playback queue.
@MainActor final class WristReplies {
    typealias Request = (String, [String: Any]) async throws -> [String: Any]
    let request: Request
    let preferences: () -> [String: Any]
    private var cursor: Int64 = 0
    private var turn: String?
    private var work: Task<Void, Never>?
    private var followUp = VoiceTurn()
    private(set) var generation = 0
    private(set) var failure: String?
    private var clips: [(data: Data, text: String)] = []
    private var offset = 0

    init(request: @escaping Request, preferences: @escaping () -> [String: Any]) {
        self.request = request; self.preferences = preferences
    }

    private static func cursorValue(_ value: Any?) -> Int64? {
        (value as? NSNumber)?.int64Value ?? (value as? String).flatMap(Int64.init)
    }

    func start() async throws {
        let boot = try await request("bootstrap", [:])
        try Task.checkCancellation()
        guard (boot["capabilities"] as? [String: Any])?["speech"] as? Bool == true else {
            throw WristReplyError("My usual voice is unavailable right now.")
        }
        if (boot["host"] as? [String: Any])?["online"] as? Bool == false { throw WristReplyError("Bunny Man’s server is offline.") }
        cursor = Self.cursorValue(boot["cursor"]) ?? 0
    }

    func takeFloor(cancelTurn: Bool = false) {
        generation += 1; clips.removeAll(); offset = 0
        if cancelTurn, let turn, followUp.interrupt(busy: true) { cancel(turn) }
    }

    func heard(_ text: String) {
        guard failure == nil else { return }
        if work != nil {
            followUp.queue(text)
            if let turn, followUp.interrupt(busy: true) { cancel(turn) }
        } else { submit(text) }
    }

    private func cancel(_ id: String) {
        Task { [request] in _ = try? await request("cancel", ["turn_id": id]) }
    }

    func submit(_ text: String, messageID: String = UUID().uuidString.lowercased()) {
        let version = generation
        work = Task {
            do {
                var args: [String: Any] = ["text": text, "mode": "talk", "client_message_id": messageID, "speech": true]
                args.merge(preferences()) { first, _ in first }
                let receipt = try await request("submit", args)
                try Task.checkCancellation()
                guard let id = receipt["turn_id"] as? String else { throw WristReplyError("I couldn’t confirm delivery.") }
                turn = id
                if followUp.pending != nil, followUp.interrupt(busy: true) { cancel(id) }
                try await receive(turn: id, version: version)
                try Task.checkCancellation()
                turn = nil; work = nil
                if let next = followUp.ready() { submit(next) }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }

    private func receive(turn: String, version: Int) async throws {
        var ended = false, speechEnded = false
        var lastEvent = Date()
        repeat {
            try Task.checkCancellation()
            let page = try await request("events", ["after": cursor, "wait": true, "turn_id": turn])
            try Task.checkCancellation()
            for event in page["events"] as? [[String: Any]] ?? [] {
                guard let next = Self.cursorValue(event["cursor"]), next > cursor else { continue }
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
                    if body["status"] as? String == "error", version == generation { throw WristReplyError("My voice couldn’t play that reply.") }
                case "end":
                    ended = true
                    if let status = body["status"] as? String, status != "completed" {
                        if status == "failed" && version == generation { throw WristReplyError("The reply didn’t finish. Try again.") }
                        speechEnded = true
                    }
                case "error" where version == generation:
                    throw WristReplyError(body["message"] as? String ?? "The reply didn’t come through.")
                default: break
                }
            }
            cursor = max(cursor, Self.cursorValue(page["cursor"]) ?? 0)
            if Date().timeIntervalSince(lastEvent) > 350 { throw WristReplyError("The reply timed out. Your conversation is saved.") }
            if !ended || (!speechEnded && version == generation), page["has_more"] as? Bool != true {
                try await Task.sleep(for: .milliseconds(90))
            }
        } while !ended || (!speechEnded && version == generation)
    }

    func packet(partial: String, canPlay: Bool, willPlay: (String) -> Void) throws -> [String: Any] {
        if let failure { throw WristReplyError(failure) }
        var reply: [String: Any] = ["generation": generation, "partial": String(partial.suffix(320)), "thinking": work != nil]
        if canPlay, let clip = clips.first {
            let end = min(clip.data.count, offset + WristAudio.packetLimit)
            reply["audio"] = clip.data.subdata(in: offset..<end)
            reply["complete"] = end == clip.data.count
            offset = end
            if end == clip.data.count {
                willPlay(clip.text)
                clips.removeFirst(); offset = 0
            }
        }
        reply["finished"] = work == nil && clips.isEmpty
        return reply
    }

    func stop() {
        work?.cancel(); work = nil; clips.removeAll(); followUp.discardPending()
    }
}
