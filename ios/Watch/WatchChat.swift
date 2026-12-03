import Foundation
import WatchConnectivity

struct WristMessage: Identifiable {
    let id, role, text: String
    init?(_ fields: [String: String]) {
        guard let id = fields["id"], let role = fields["role"], let text = fields["text"] else { return nil }
        self.id = id; self.role = role; self.text = text
    }
}

@MainActor final class WatchChat: NSObject, ObservableObject, WCSessionDelegate, WristVoiceLink {
    @Published private(set) var messages: [WristMessage] = []
    @Published private(set) var waiting = false
    @Published private(set) var loading = true
    @Published private(set) var sending = false
    @Published private(set) var issue = ""
    @Published private(set) var pendingText = ""
    private var requestID = UUID()
    private var monitor: Task<Void, Never>?
    private var generation = UUID()
    private var visible = false
    private let phone = WCSession.default
    private var direct: WatchNetworkVoice?
    private var setup: Task<WatchAccess?, Never>?
    var voicePacketInterval: Int { direct == nil ? 95 : 200 }
    private var usePhoneFor: String?
    private var tryNetworkFor: String?
    var onPlaybackInterrupted: ((String, Int) -> Void)?

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard message["action"] as? String == "interrupt", let id = message["session"] as? String,
              let generation = message["generation"] as? Int else { return }
        Task { @MainActor in self.onPlaybackInterrupted?(id, generation) }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext context: [String: Any]) {
        Task { @MainActor in
            WatchAccess.applySettings(context)
            if context["signedIn"] as? Bool == false {
                self.setup?.cancel()
                self.direct?.stop()
                self.direct = nil
            }
        }
    }

    private var audioReport: [String: Any] = [:]

    func reportAudio(session: String, stage: String, code: Int) {
        var events = audioReport["session"] as? String == session ? audioReport["events"] as? [[String: Any]] ?? [] : []
        if let last = events.last, last["stage"] as? String == stage, last["code"] as? Int == code { return }
        events.append(["stage": stage, "code": code, "at": Int(Date().timeIntervalSince1970)])
        audioReport = ["session": session, "events": Array(events.suffix(16)),
                       "build": Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0]
        flushAudioReport()
    }

    private func flushAudioReport() {
        guard phone.activationState == .activated, !audioReport.isEmpty else { return }
        try? phone.updateApplicationContext(["watchAudio": audioReport])
    }

    override init() {
        super.init()
        phone.delegate = self
        phone.activate()
    }

    func foreground(_ active: Bool) {
        visible = active
        if active { refresh() }
        else { generation = UUID(); monitor?.cancel() }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        Task { @MainActor in self.flushAudioReport(); await self.updateAccess(); self.refresh() }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in await self.updateAccess(); self.refresh() }
    }

    @discardableResult private func updateAccess() async -> WatchAccess? {
        if let setup { return await setup.value }
        guard phone.activationState == .activated, phone.isReachable else { return WatchAccess.stored() }
        let task = Task { () -> WatchAccess? in
            do {
                let fields = try await deliver(["action": "watchSetup"])
                try Task.checkCancellation()
                return try WatchAccess.save(fields)
            } catch {
                if (error as? WristError)?.signedOut == true { Keychain.delete("voiceAccess") }
                return WatchAccess.stored()
            }
        }
        setup = task
        let value = await task.value
        setup = nil
        return value
    }

    func awaitConnection() async throws {
        for _ in 0..<20 {
            if WatchAccess.stored() != nil || (phone.activationState == .activated && phone.isReachable) { return }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw WristError("Open Bunny Man near your signed-in iPhone once to connect your watch.")
    }

    func call(_ request: [String: Any]) async throws -> [String: Any] {
        let action = request["action"] as? String
        if let id = request["session"] as? String {
            if action == "voiceStart" {
                // Nearby, recognize on the phone and let it use its own internet connection.
                // If the phone sleeps or goes out of range the watch has its own route.
                if phone.isReachable, tryNetworkFor != id {
                    do {
                        let ready = try await deliver(request)
                        try Task.checkCancellation()
                        usePhoneFor = id
                        return ready
                    } catch {
                        try Task.checkCancellation()
                        if (error as? WristError)?.signedOut == true {
                            Keychain.delete("voiceAccess")
                            throw error
                        }
                        if WatchAccess.stored() == nil, await updateAccess() == nil { throw error }
                    }
                }
                tryNetworkFor = nil
                guard let access = WatchAccess.stored() else {
                    throw WristError("Open Bunny Man near your signed-in iPhone once to connect your watch.")
                }
                let link = WatchNetworkVoice(session: id, request: access.request, preferences: access.preferences)
                do {
                    try await link.start()
                    try Task.checkCancellation()
                    direct = link; usePhoneFor = nil
                    return ["ready": true]
                } catch {
                    link.stop()
                    throw error
                }
            } else if let link = direct, link.session == id {
                if action == "voiceAudio" { return try await link.exchange(request) }
                if action == "voiceEnd" { direct = nil; link.stop(); return [:] }
            }
            if action == "voiceAudio" && usePhoneFor == id && !phone.isReachable && WatchAccess.stored() != nil {
                tryNetworkFor = id
                return ["needsStart": true]
            }
        }
        guard phone.activationState == .activated, phone.isReachable else {
            throw WristError("I can’t reach your iPhone. Check its Bluetooth and internet connection.")
        }
        if action == "voiceAudio" || action == "voiceStart" {
            for attempt in 0...2 {
                do { return try await deliver(request) }
                catch let error as NSError where error.domain == WCErrorDomain {
                    try Task.checkCancellation()
                    if action == "voiceAudio", (!phone.isReachable || attempt == 2), WatchAccess.stored() != nil {
                        tryNetworkFor = request["session"] as? String
                        return ["needsStart": true]
                    }
                    if attempt == 2 { throw error }
                    try await Task.sleep(for: .milliseconds(250))
                }
            }
        }
        return try await deliver(request)
    }

    private func deliver(_ request: [String: Any]) async throws -> [String: Any] {
        try await withCheckedThrowingContinuation { continuation in
            phone.sendMessage(request, replyHandler: { reply in
                if let text = reply["error"] as? String { continuation.resume(throwing: WristError(text, signedOut: reply["signedOut"] as? Bool == true)) }
                else { continuation.resume(returning: reply) }
            }, errorHandler: { continuation.resume(throwing: $0) })
        }
    }

    func refresh() {
        guard visible, !sending else { return }
        monitor?.cancel()
        let token = UUID()
        generation = token
        monitor = Task {
            do {
                repeat {
                    let snapshot = try await call(["action": "history"])
                    guard generation == token else { return }
                    messages = (snapshot["messages"] as? [[String: String]] ?? []).compactMap(WristMessage.init)
                    loading = false; issue = ""; waiting = snapshot["busy"] as? Bool == true
                    guard waiting else { return }
                    var cursor = snapshot["cursor"] as? NSNumber ?? 0
                    // Page lightweight events while the host answers. Resync even if a receipt was lost.
                    for _ in 0..<8 {
                        try await Task.sleep(for: .seconds(2))
                        let changes = try await call(["action": "changes", "cursor": cursor])
                        guard generation == token else { return }
                        cursor = changes["cursor"] as? NSNumber ?? cursor
                        if changes["refresh"] as? Bool == true { break }
                    }
                } while !Task.isCancelled
            } catch where generation == token { report(error) }
            catch {}
        }
    }

    func ask(_ input: String) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !sending, !waiting else { return }
        if text != pendingText { requestID = UUID(); pendingText = text }
        generation = UUID(); monitor?.cancel()
        sending = true; issue = ""
        Task {
            do {
                _ = try await call(["action": "ask", "id": requestID.uuidString, "text": text])
                pendingText = ""; waiting = true; sending = false
                refresh()
            } catch {
                sending = false; report(error)
            }
        }
    }

    func discard() {
        pendingText = ""; issue = ""; requestID = UUID()
        refresh()
    }

    private func report(_ error: Error) {
        if (error as? WristError)?.signedOut == true { messages = []; pendingText = "" }
        loading = false; waiting = false; issue = error.localizedDescription
    }
}

private struct WristError: LocalizedError {
    let errorDescription: String?
    let signedOut: Bool
    init(_ text: String, signedOut: Bool = false) { errorDescription = text; self.signedOut = signedOut }
}
