import AVFoundation
import SwiftUI
import WatchKit

private struct AudioIssue: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

/// One producer on the input tap, one consumer on the paired-device link.
private final class WristMicrophone: @unchecked Sendable {
    private let lock = NSLock()
    private var samples = Data()
    private var overrun = false
    private let converter: AVAudioConverter

    init(source: AVAudioFormat) throws {
        guard let converter = AVAudioConverter(from: source, to: WristAudio.format) else { throw AudioIssue("The watch microphone format is unavailable.") }
        self.converter = converter
    }

    func append(_ input: AVAudioPCMBuffer) {
        let capacity = UInt32(ceil(Double(input.frameLength) * 16000 / input.format.sampleRate)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: WristAudio.format, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true; status.pointee = .haveData; return input
        }
        lock.lock(); defer { lock.unlock() }
        if error != nil || samples.count > 320_000 { overrun = true; return }
        guard let data = output.int16ChannelData?[0] else { return }
        samples.append(UnsafeRawPointer(data).assumingMemoryBound(to: UInt8.self), count: Int(output.frameLength) * 2)
    }

    func take() throws -> Data {
        lock.lock(); defer { lock.unlock() }
        if overrun { throw AudioIssue("Your phone couldn’t keep up with the microphone. Move it closer and try again.") }
        let count = min(samples.count, WristAudio.packetLimit)
        let packet = Data(samples.prefix(count))
        samples.removeFirst(count)
        return packet
    }
}

@MainActor final class WristVoice: ObservableObject {
    @Published private(set) var active = false
    @Published private(set) var status = ""
    @Published private(set) var partial = ""
    @Published private(set) var problem = ""
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var mic: WristMicrophone?
    private var worker: Task<Void, Never>?
    private var session: String?
    private var playbackEpoch = 0
    private var remoteGeneration = 0
    private var scheduled = 0
    private var clip = Data()
    private var playbackFormat: AVAudioFormat?
    private var configured = false
    private var observers: [NSObjectProtocol] = []

    init() {
        observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue else { return }
            Task { @MainActor in
                guard let self, self.active else { return }
                self.problem = "Another audio session interrupted the conversation."
                self.stop()
            }
        })
    }

    private var send: (([String: Any]) async throws -> [String: Any])?
    func start(using chat: WatchChat) {
        guard !active else { return }
        active = true; problem = ""; partial = ""; status = "Starting…"
        let id = UUID().uuidString
        session = id
        remoteGeneration = 0
        chat.onPlaybackInterrupted = { [weak self] interrupted, generation in
            guard let self, self.session == interrupted else { return }
            self.advance(to: generation)
        }
        send = { [weak chat] request in
            guard let chat else { throw CancellationError() }
            return try await chat.call(request)
        }
        worker = Task {
            do {
                guard await AVAudioApplication.requestRecordPermission() else { throw AudioIssue("Allow the microphone on your watch to talk.") }
                try Task.checkCancellation()
                try await startAudio()
                status = "Connecting to iPhone…"
                try await chat.awaitPhone()
                try Task.checkCancellation()
                _ = try await chat.call(["action": "voiceStart", "session": id])
                try Task.checkCancellation()
                status = "Listening"
                WKInterfaceDevice.current().play(.start)
                var seq = 0
                var lastInput = Date()
                let clock = ContinuousClock()
                while !Task.isCancelled {
                    guard engine.isRunning, let mic else { throw AudioIssue("The watch microphone stopped. Tap Talk to reconnect.") }
                    let nextPoll = clock.now + .milliseconds(95)
                    let pcm = try mic.take()
                    if !pcm.isEmpty { lastInput = Date() }
                    guard Date().timeIntervalSince(lastInput) < 4 else { throw AudioIssue("The watch microphone is silent. Tap Talk to reconnect.") }
                    seq += 1
                    let reply = try await chat.call(["action": "voiceAudio", "session": id, "seq": seq, "pcm": pcm,
                                                     "playing": scheduled > 0, "canPlay": scheduled < 2])
                    try Task.checkCancellation()
                    guard let next = reply["generation"] as? Int else { throw AudioIssue("Update Bunny Man on your iPhone.") }
                    // An out-of-band interruption can arrive before an older packet reply.
                    guard next >= remoteGeneration else { continue }
                    advance(to: next)
                    if let bytes = reply["audio"] as? Data {
                        guard clip.count + bytes.count <= 5_000_000 else { throw URLError(.dataLengthExceedsMaximum) }
                        clip.append(bytes)
                        if reply["complete"] as? Bool == true {
                            try play(clip)
                            clip.removeAll(keepingCapacity: true)
                        }
                    }
                    let words = reply["partial"] as? String ?? ""
                    if partial != words { partial = words }
                    let state = !words.isEmpty ? "Listening" : scheduled > 0 ? "Speaking" : reply["thinking"] as? Bool == true ? "Thinking…" : "Listening"
                    if status != state { status = state }
                    if pcm.count < WristAudio.packetLimit && reply["audio"] == nil {
                        try await clock.sleep(until: nextPoll)
                    }
                }
            } catch {
                if session == id { problem = error.localizedDescription; stop() }
            }
        }
    }

    private func startAudio() async throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .voiceChat)
        guard try await session.activate(options: []) else { throw AudioIssue("The watch audio session couldn’t start.") }
        if Task.isCancelled {
            if self.session == nil { try? session.setActive(false) }
            throw CancellationError()
        }
        configured = true
        let input = engine.inputNode
        // Keep the output on this engine so hardware echo cancellation has the playback reference.
        // Some routes lack hardware voice processing. The recognizer also filters playback echo.
        try? input.setVoiceProcessingEnabled(true)
        var source = input.outputFormat(forBus: 0)
        if source.sampleRate == 0 || source.channelCount == 0 {
            try? input.setVoiceProcessingEnabled(false)
            try session.setMode(.default)
            for _ in 0..<8 {
                try await Task.sleep(for: .milliseconds(100))
                source = input.outputFormat(forBus: 0)
                if source.sampleRate > 0 && source.channelCount > 0 { break }
            }
        }
        guard source.sampleRate > 0, source.channelCount > 0 else { throw AudioIssue("No watch microphone is available.") }
        let capture = try WristMicrophone(source: source)
        let output = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)!
        if player.engine == nil { engine.attach(player) }
        engine.connect(player, to: engine.mainMixerNode, format: output)
        playbackFormat = output
        input.installTap(onBus: 0, bufferSize: 1024, format: source) { frame, _ in capture.append(frame) }
        mic = capture
        engine.prepare()
        try engine.start()
    }

    private func play(_ bytes: Data) throws {
        let audio = try HostedClip.decode(bytes)
        guard let output = playbackFormat, let converter = AVAudioConverter(from: audio.format, to: output),
              let pcm = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: UInt32(Double(audio.frameLength) * output.sampleRate / audio.format.sampleRate) + 64)
        else { throw URLError(.cannotDecodeContentData) }
        var supplied = false, error: NSError?
        converter.convert(to: pcm, error: &error) { _, status in
            if supplied { status.pointee = .endOfStream; return nil }
            supplied = true; status.pointee = .haveData; return audio
        }
        guard error == nil, pcm.frameLength > 0 else { throw URLError(.cannotDecodeContentData) }
        let epoch = playbackEpoch
        scheduled += 1
        player.scheduleBuffer(pcm, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.playbackEpoch == epoch else { return }
                self.scheduled -= 1
            }
        }
        if !player.isPlaying { player.play() }
    }

    private func advance(to generation: Int) {
        guard generation > remoteGeneration else { return }
        remoteGeneration = generation
        silence()
    }

    private func silence() {
        playbackEpoch += 1; scheduled = 0; clip.removeAll()
        if player.engine != nil { player.stop() }
    }

    func dismissProblem() { problem = "" }

    func stop() {
        guard let id = session else { return }
        session = nil; worker?.cancel(); worker = nil
        silence()
        if mic != nil { engine.inputNode.removeTap(onBus: 0); mic = nil }
        engine.stop()
        if configured { try? AVAudioSession.sharedInstance().setActive(false); configured = false }
        active = false; partial = ""
        if let send { Task { _ = try? await send(["action": "voiceEnd", "session": id]) } }
        send = nil
    }
}
