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
    private var startingVoice: Task<Void, Error>?

    private var reporting = false

    // WatchConnectivity retains the latest snapshot even if the phone was suspended.
    private func uploadAudioReport() async {
        guard !reporting, !sample, account.signedIn, account.registered else { return }
        reporting = true
        defer { reporting = false }
        var delay = 1
        while account.signedIn, let report = WCSession.default.receivedApplicationContext["watchAudio"] as? [String: Any],
              let events = report["events"] as? [[String: Any]], let last = events.last,
              let session = report["session"] as? String, let at = last["at"] as? Int,
              let stage = last["stage"] as? String, let code = last["code"] as? Int {
            let receipt = [session, String(at), stage, String(code)].joined(separator: "/")
            if UserDefaults.standard.string(forKey: "watchAudioReceipt") == receipt { return }
            do {
                _ = try await relay.clientRequest("watch_diagnostics", report)
                UserDefaults.standard.set(receipt, forKey: "watchAudioReceipt")
                delay = 1
            } catch {
                if delay > 8 { return }
                try? await Task.sleep(for: .seconds(delay))
                delay *= 2
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext context: [String: Any]) {
        Task { @MainActor in await self.uploadAudioReport() }
    }

    private var preferences: [String: String] {
        ["voice": UserDefaults.standard.string(forKey: "hostedVoice") ?? "",
         "model": UserDefaults.standard.string(forKey: "assistantModel") ?? ""]
    }

    func syncSettings() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else { return }
        var context: [String: Any] = preferences
        context["signedIn"] = account.signedIn
        try? session.updateApplicationContext(context)
    }

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        Task { @MainActor in self.syncSettings(); await self.uploadAudioReport() }
    }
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
            Task { await self.uploadAudioReport() }
        }
        switch request["action"] as? String {
        case "watchSetup":
            var access = try await relay.clientRequest("watch_pair", [:])
            access["url"] = Relay.url.appendingPathComponent("functions/v1/assistant/watch").absoluteString
            for (key, value) in preferences { access[key] = value }
            return access
        case "voiceStart", "voiceRecordedStart":
            guard let id = request["session"] as? String, UUID(uuidString: id) != nil else { throw AccountError("Invalid watch session.") }
            if let voice, voice.id == id, !voice.stopped {
                try await startingVoice?.value
                return ["ready": true]
            }
            startingVoice?.cancel()
            voice?.stop()
            let next = WatchVoiceConversation(id: id, relay: relay)
            next.onPlaybackInterrupted = { generation in
                guard WCSession.default.isReachable else { return }
                WCSession.default.sendMessage(["action": "interrupt", "session": id, "generation": generation],
                                              replyHandler: nil, errorHandler: nil)
            }
            voice = next
            let recorded = request["action"] as? String == "voiceRecordedStart"
            let start = Task { try await next.start(recorded: recorded) }
            startingVoice = start
            defer { if voice === next { startingVoice = nil } }
            do { try await start.value } catch { next.stop(); if voice === next { voice = nil; startingVoice = nil }; throw error }
            return ["ready": true]
        case "voiceAudio", "voiceEnd":
            guard let voice, voice.id == request["session"] as? String else {
                if request["resume"] as? Bool == true { return ["needsStart": true] }
                throw AccountError("Voice ended. Tap Talk to reconnect.")
            }
            if voice.linkExpired && request["resume"] as? Bool == true {
                voice.stop(); self.voice = nil
                return ["needsStart": true]
            }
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
