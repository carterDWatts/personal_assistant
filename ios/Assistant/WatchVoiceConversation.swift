import Foundation
import Speech

/// The watch owns the microphone and speaker. The phone recognizes its input and relays only
/// this conversation's generated audio back over the same paired link.
@MainActor final class WatchVoiceConversation {
    let id: String
    private let replies: WristReplies
    var onPlaybackInterrupted: ((Int) -> Void)?
    private let recognition = LiveVoice()
    private var watchdog: Task<Void, Never>?
    private var lastReply: [String: Any]?
    private var lastPacket = 0
    private var lastSeen = Date()
    private(set) var stopped = false
    var linkExpired: Bool { Date().timeIntervalSince(lastSeen) > 35 }
    private var failure: String?
    private var recording: WatchRecording?

    init(id: String, relay: Transport) {
        self.id = id
        self.replies = WristReplies(request: relay.clientRequest, preferences: {
            var selection: [String: Any] = [:]
            for (key, field) in [("assistantModel","model"),("hostedVoice","voice")] {
                if let value = UserDefaults.standard.string(forKey: key), !value.isEmpty { selection[field] = value }
            }
            return selection
        })
        recognition.onSpeech = { [weak self] in self?.takeFloor() }
        recognition.onUtterance = { [weak self] in self?.replies.heard($0) }
        recognition.onError = { [weak self] in self?.fail($0) }
    }

    func start(recorded: Bool = false) async throws {
        if recorded { recording = try WatchRecording() } else { try recognition.beginWatchInput() }
        try await replies.start()
        guard !stopped else { throw CancellationError() }
        lastSeen = Date()
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self else { return }
                if self.linkExpired { self.fail("The watch connection ended. Tap Talk to reconnect."); return }
            }
        }
    }

    private func takeFloor(cancelTurn: Bool = false) {
        replies.takeFloor(cancelTurn: cancelTurn)
        if recognition.speaking { onPlaybackInterrupted?(replies.generation) }
        recognition.watchFinishedPlaying()
    }

    func exchange(_ message: [String: Any]) throws -> [String: Any] {
        if let failure { throw AccountError(failure) }
        guard !stopped, !linkExpired,
              let seq = message["seq"] as? Int,
              let bytes = message["pcm"] as? Data else { throw AccountError("The watch audio connection was interrupted. Tap Talk to reconnect.") }
        if seq == lastPacket, let lastReply { lastSeen = Date(); return lastReply }
        guard seq == lastPacket + 1 else { throw AccountError("Watch audio packets arrived out of order.") }
        lastPacket = seq; lastSeen = Date()
        if message["interrupt"] as? Bool == true {
            takeFloor(cancelTurn: true)
        }
        if let available = message["captureReady"] as? Bool { recognition.setWatchInputAvailable(available) }
        if message["playing"] as? Bool != true { recognition.watchFinishedPlaying() }
        if let chunk = message["recording"] as? Data {
            guard let recording, bytes.isEmpty else { throw AccountError("Unexpected watch recording.") }
            try recording.accept(chunk, end: message["endRecording"] as? Bool == true) { [weak self] result in
                guard let self, !self.stopped else { return }
                self.recording = nil
                switch result {
                case .success(let words): self.replies.submit(words, messageID: self.id.lowercased())
                case .failure(let error): self.fail(error.localizedDescription)
                }
            }
        }
        if let recording, recording.timedOut { throw AccountError("Transcribing the watch recording timed out.") }
        if !bytes.isEmpty {
            guard recognition.active else { throw AccountError("Unexpected watch microphone audio.") }
            try recognition.feedWatchInput(bytes)
        }
        var reply = try replies.packet(partial: recognition.transcript, canPlay: message["canPlay"] as? Bool == true) {
            if recognition.active { recognition.watchWillPlay($0) }
        }
        if recording != nil { reply["finished"] = false }
        lastReply = reply
        return reply
    }

    private func fail(_ reason: String) { failure = reason; stop() }

    func stop() {
        guard !stopped else { return }
        stopped = true
        watchdog?.cancel(); replies.stop()
        recording?.cancel(); recording = nil
        recognition.stop()
    }
}

/// A saved WatchKit recording is one utterance, including any pauses within it.
@MainActor private final class WatchRecording {
    private let recognizer: SFSpeechRecognizer
    private var bytes = Data()
    private var task: SFSpeechRecognitionTask?
    private var started: Date?
    private let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
    var timedOut: Bool { started.map { Date().timeIntervalSince($0) > 90 } ?? false }

    init() throws {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            throw AccountError("Open Bunny Man on your iPhone and tap Talk once to allow speech recognition.")
        }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")), recognizer.isAvailable else {
            throw AccountError("Speech recognition is unavailable on your iPhone.")
        }
        self.recognizer = recognizer
    }

    func accept(_ chunk: Data, end: Bool, completion: @escaping (Result<String, Error>) -> Void) throws {
        guard started == nil, !chunk.isEmpty, chunk.count <= WristAudio.packetLimit,
              bytes.count + chunk.count <= WristAudio.recordingLimit else { throw AccountError("Invalid watch recording.") }
        bytes.append(chunk)
        guard end else { return }
        started = Date()
        try bytes.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        bytes = Data()
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = false
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition &&
            (UserDefaults.standard.object(forKey: "onDeviceRecognition") as? Bool ?? true)
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard result?.isFinal == true || error != nil else { return }
            let text = result?.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            Task { @MainActor in
                guard let self, self.task != nil else { return }
                self.task = nil
                if !text.isEmpty { completion(.success(text)) }
                else { completion(.failure(error ?? AccountError("I couldn’t hear any words in that recording."))) }
            }
        }
    }

    func cancel() { task?.cancel(); task = nil }
    deinit { try? FileManager.default.removeItem(at: url) }
}
