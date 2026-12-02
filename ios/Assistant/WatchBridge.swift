import Foundation
import WatchConnectivity

/// Only the paired watch can use this session. Account credentials stay on the phone.
@MainActor final class WatchBridge: NSObject, WCSessionDelegate {
    static let shared = WatchBridge()
    private let relay: Transport
    private let sample: Bool

    private override init() {
        #if DEBUG
        sample = ProcessInfo.processInfo.arguments.contains("--sample")
        #else
        sample = false
        #endif
        relay = sample ? MockTransport() : RelayTransport()
        super.init()
    }
    private let account = Account.shared
    private var voice: WatchVoiceConversation?

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {}
    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) { session.activate() }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any],
                             replyHandler: @escaping ([String: Any]) -> Void) {
        Task { @MainActor in
            do { replyHandler(try await self.handle(message)) }
            catch { replyHandler(["error": error.localizedDescription]) }
        }
    }

    private func handle(_ request: [String: Any]) async throws -> [String: Any] {
        guard sample || account.signedIn else {
            voice?.stop(); voice = nil
            return ["error": "Sign in to Bunny Man on your iPhone.", "signedOut": true]
        }
        if !sample && !account.registered {
            _ = try await relay.clientRequest("register", ["name": "iPhone"])
            account.registered = true
        }
        switch request["action"] as? String {
        case "voiceStart", "voiceDictationStart":
            var dictation: String?
            if request["action"] as? String == "voiceDictationStart" {
                guard let words = (request["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !words.isEmpty, words.count <= 4000 else { throw AccountError("Try a shorter message.") }
                dictation = words
            }
            guard let id = request["session"] as? String, UUID(uuidString: id) != nil else { throw AccountError("Invalid watch session.") }
            voice?.stop()
            let next = WatchVoiceConversation(id: id, relay: relay)
            next.onPlaybackInterrupted = { generation in
                guard WCSession.default.isReachable else { return }
                WCSession.default.sendMessage(["action": "interrupt", "session": id, "generation": generation],
                                              replyHandler: nil, errorHandler: nil)
            }
            voice = next
            do { try await next.start(dictation: dictation) } catch { next.stop(); if voice === next { voice = nil }; throw error }
            return ["ready": true]
        case "voiceAudio", "voiceEnd":
            guard let voice, voice.id == request["session"] as? String else { throw AccountError("Voice ended. Tap Talk to reconnect.") }
            if request["action"] as? String == "voiceEnd" { voice.stop(); self.voice = nil; return [:] }
            do { return try voice.exchange(request) } catch { voice.stop(); throw error }
        case "history":
            let snapshot = try await relay.clientRequest("bootstrap", [:])
            let rows = snapshot["history"] as? [[String: Any]] ?? []
            let messages: [[String: String]] = rows.compactMap { row in
                guard let role = row["role"] as? String, ["user", "assistant"].contains(role),
                      let content = row["content"] as? String, !content.isEmpty,
                      let id = row["id"] as? NSNumber else { return nil }
                let flags = row["payload"] as? [String: Any]
                guard flags?["proactive"] as? Bool != true, flags?["inbox_cancelled"] as? Bool != true else { return nil }
                // Keep the complete property list below WatchConnectivity's message size limit.
                let prefix = content.unicodeScalars.prefix(1100)
                return ["id": id.stringValue, "role": role, "text": String(prefix) + (prefix.endIndex == content.unicodeScalars.endIndex ? "" : "…")]
            }.suffix(10).map { $0 }
            return ["messages": messages, "cursor": snapshot["cursor"] as? NSNumber ?? 0,
                    "busy": snapshot["active_turn"] is [String: Any]]
        case "ask":
            guard let text = request["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  text.count <= 4000, let raw = request["id"] as? String, let id = UUID(uuidString: raw) else {
                throw AccountError("Try a shorter message.")
            }
            var args: [String: Any] = ["client_message_id": id.uuidString.lowercased(), "text": text]
            if let model = UserDefaults.standard.string(forKey: "assistantModel"), !model.isEmpty { args["model"] = model }
            let reply = try await relay.clientRequest("submit", args)
            guard reply["turn_id"] is String else { throw AccountError("I couldn’t confirm delivery. Tap Retry.") }
            return ["accepted": true]
        case "changes":
            guard let after = request["cursor"] as? NSNumber, after.int64Value >= 0 else { throw AccountError("Refresh the conversation.") }
            let page = try await relay.clientRequest("events", ["after": after, "wait": false])
            let events = page["events"] as? [[String: Any]] ?? []
            let kinds = events.compactMap { ($0["payload"] as? [String: Any])?["type"] as? String }
            return ["cursor": events.last?["cursor"] as? NSNumber ?? after,
                    "refresh": kinds.contains("end") || kinds.contains("history") || kinds.contains("error")]
        default:
            throw AccountError("Update Bunny Man on both devices.")
        }
    }
}
