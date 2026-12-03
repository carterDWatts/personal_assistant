import Foundation

/// Only the paired iPhone can provision this credential. It authorizes live watch conversations.
struct WatchAccess: Codable {
    let url: URL
    let grant: String
    let expires: TimeInterval
    var voice, model: String

    static func stored() -> Self? {
        guard let data = Keychain.get("voiceAccess"), let value = try? JSONDecoder().decode(Self.self, from: data),
              value.expires > Date().timeIntervalSince1970 + 5 else { return nil }
        return value
    }

    static func save(_ fields: [String: Any]) throws -> Self {
        let data = try JSONSerialization.data(withJSONObject: fields)
        let value = try JSONDecoder().decode(Self.self, from: data)
        guard value.url.scheme == "https", value.url.host != nil, value.grant.hasPrefix("wrist1.") else {
            throw WristReplyError("My watch connection couldn’t be set up.")
        }
        Keychain.set("voiceAccess", data)
        return value
    }

    static func applySettings(_ fields: [String: Any]) {
        guard let signedIn = fields["signedIn"] as? Bool else { return }
        guard signedIn else { Keychain.delete("voiceAccess"); return }
        guard var value = stored(), let voice = fields["voice"] as? String, let model = fields["model"] as? String,
              value.voice != voice || value.model != model else { return }
        value.voice = voice
        value.model = model
        if let data = try? JSONEncoder().encode(value) { Keychain.set("voiceAccess", data) }
    }

    var preferences: [String: Any] { ["voice": voice, "model": model].filter { !$0.value.isEmpty } }

    func request(_ action: String, _ args: [String: Any]) async throws -> [String: Any] {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"; req.timeoutInterval = 12; req.allowsCellularAccess = true
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Watch " + grant, forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["action": action, "args": args])
        for attempt in 0...2 {
            try Task.checkCancellation()
            do {
                let (data, response) = try await URLSession.shared.data(for: req, delegate: WatchRedirectPolicy.shared)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if [401,403].contains(status) {
                    Keychain.delete("voiceAccess")
                    throw WristReplyError("Open Bunny Man beside your signed-in iPhone once to reconnect your watch.")
                }
                if status >= 500 && attempt < 2 { throw URLError(.cannotConnectToHost) }
                guard status == 200, let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw WristReplyError(status == 409 ? "I’m still finishing another reply." : "My watch connection couldn’t finish that request.")
                }
                return reply
            } catch let e as URLError where attempt < 2 && e.code != .cancelled {
                try await Task.sleep(for: .milliseconds(200 * (attempt + 1)))
            }
        }
        throw URLError(.notConnectedToInternet)
    }
}

private final class WatchRedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = WatchRedirectPolicy()
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

@MainActor final class WatchNetworkVoice {
    let session: String
    private let request: WristReplies.Request
    private let replies: WristReplies
    private var echo = PlaybackEcho()
    private var interruption = PlaybackInterruption()
    private var heardSpeech = false
    private var stopped = false
    private var sequenceBase = 0

    init(session: String, request: @escaping WristReplies.Request, preferences: [String: Any]) {
        self.session = session
        self.request = request
        replies = WristReplies(request: request, preferences: { preferences })
    }

    func start() async throws {
        try await replies.start()
        _ = try await request("start", ["session": session])
        try Task.checkCancellation()
    }

    func exchange(_ packet: [String: Any]) async throws -> [String: Any] {
        guard let bytes = packet["pcm"] as? Data, let seq = packet["seq"] as? Int else { throw URLError(.cannotDecodeRawData) }
        var payload: [String: Any] = ["session": session, "seq": seq - sequenceBase, "pcm": bytes.base64EncodedString()]
        var response = try await request("audio", payload)
        if response["needsStart"] as? Bool == true {
            // A restarted recognizer loses its buffer. Keep the pending turn and playback queue.
            _ = try await request("start", ["session": session])
            sequenceBase = seq - 1
            payload["seq"] = 1
            heardSpeech = false; interruption = PlaybackInterruption()
            response = try await request("audio", payload)
        }
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        guard response["text"] is String else { throw WristReplyError("My watch microphone stream could not reconnect.") }
        if packet["playing"] as? Bool != true { echo.finished() }
        let text = response["text"] as? String ?? "", final = response["final"] as? Bool == true
        let echoing = echo.suppressDuringPlayback(text, final: final)
        if !text.isEmpty && !echoing {
            if !heardSpeech && interruption.accept(text, guarded: echo.isRecent(), final: final) {
                heardSpeech = true
                replies.takeFloor()
            }
            if final && heardSpeech { replies.heard(text) }
        } else if echoing { interruption = PlaybackInterruption() }
        if final { heardSpeech = false; interruption = PlaybackInterruption() }
        return try replies.packet(partial: echoing || final ? "" : text, canPlay: packet["canPlay"] as? Bool == true) { echo.record($0) }
    }

    func stop() {
        stopped = true
        replies.stop()
        Task { [request, session] in _ = try? await request("end", ["session": session]) }
    }
}
