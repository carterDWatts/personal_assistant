import AVFoundation
import os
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
    private var converter: AVAudioConverter

    init(source: AVAudioFormat) throws {
        guard let converter = AVAudioConverter(from: source, to: WristAudio.format) else { throw AudioIssue("The watch microphone format is unavailable.") }
        self.converter = converter
    }

    func append(_ input: AVAudioPCMBuffer) {
        let capacity = UInt32(ceil(Double(input.frameLength) * 16000 / input.format.sampleRate)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: WristAudio.format, frameCapacity: capacity) else { return }
        if input.format != converter.inputFormat {
            guard let next = AVAudioConverter(from: input.format, to: WristAudio.format) else {
                lock.lock(); overrun = true; lock.unlock()
                return
            }
            converter = next
        }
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

    var hasSamples: Bool {
        lock.lock(); defer { lock.unlock() }
        return !samples.isEmpty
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

/// Voice processing can leave an engine bound to an unusable input. Each attempt owns
/// its own graph, tap and session activation, including cleanup after a partial start.
@MainActor final class WristAudioRoute {
    enum Mode { case voiceProcessing, native }
    private static let log = Logger(subsystem: "com.carterwatts.assistant.watchkitapp", category: "voice")
    let engine = AVAudioEngine()
    let player = AVAudioPlayerNode()
    private var capture: WristMicrophone?
    private static weak var sessionOwner: WristAudioRoute?
    private(set) var playbackFormat: AVAudioFormat?

    static func open(attempt: @MainActor (Mode) throws -> WristAudioRoute = { try WristAudioRoute(mode: $0) }) async throws -> WristAudioRoute {
        func ready(_ mode: Mode) async throws -> WristAudioRoute {
            try Task.checkCancellation()
            let route = try attempt(mode)
            do {
                try await route.waitForInput()
                return route
            } catch {
                route.close()
                throw error
            }
        }

        do { return try await ready(.voiceProcessing) }
        catch {
            try Task.checkCancellation()
            log.notice("Retrying with native watch audio: \(error.localizedDescription, privacy: .public)")
            return try await ready(.native)
        }
    }

    // watchOS can stop a newly started engine as its hardware format settles. Confirm
    // the tap is delivering audio, retaining those first samples for transcription.
    private func waitForInput() async throws {
        var restarted = false
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(50))
            if !engine.isRunning {
                guard !restarted else { break }
                restarted = true
                do { try engine.start() } catch {
                    throw AudioIssue("Couldn’t restart the watch microphone (" + String((error as NSError).code) + ").")
                }
            }
            if capture?.hasSamples == true { return }
        }
        throw AudioIssue("The watch microphone didn’t deliver any audio.")
    }

    init(mode: Mode) throws {
        let session = AVAudioSession.sharedInstance()
        var stage = "configure the watch microphone"
        do {
            try session.setCategory(.playAndRecord, mode: mode == .voiceProcessing ? .voiceChat : .default)
            stage = "activate watch audio"
            try session.setActive(true)
            Self.sessionOwner = self

            let input = engine.inputNode
            if mode == .voiceProcessing {
                stage = "enable echo cancellation"
                try input.setVoiceProcessingEnabled(true)
            }
            let hardware = input.inputFormat(forBus: 0)
            let source = input.outputFormat(forBus: 0)
            guard hardware.sampleRate > 0, hardware.channelCount > 0,
                  source.sampleRate > 0, source.channelCount > 0 else {
                throw AudioIssue("The watch microphone has no active input.")
            }
            let rate = engine.outputNode.outputFormat(forBus: 0).sampleRate
            guard rate > 0, let output = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else {
                throw AudioIssue("The watch has no active speaker or headphones.")
            }
            let mic = try WristMicrophone(source: source)
            playbackFormat = output
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: output)
            input.installTap(onBus: 0, bufferSize: 1024, format: nil) { frame, _ in mic.append(frame) }
            capture = mic
            stage = "start the watch microphone and speaker"
            engine.prepare()
            try engine.start()
        } catch {
            close()
            if error is AudioIssue { throw error }
            throw AudioIssue("Couldn’t " + stage + " (" + String((error as NSError).code) + ").")
        }
    }

    func microphonePacket() throws -> Data {
        guard engine.isRunning, let capture else { throw AudioIssue("The watch microphone stopped. Tap Talk to reconnect.") }
        return try capture.take()
    }

    func close() {
        if player.isPlaying { player.stop() }
        engine.stop()
        if capture != nil {
            engine.inputNode.removeTap(onBus: 0)
            capture = nil
        }
        if Self.sessionOwner === self {
            try? AVAudioSession.sharedInstance().setActive(false)
            Self.sessionOwner = nil
        }
    }
}

@MainActor final class WristVoice: ObservableObject {
    @Published private(set) var active = false
    @Published private(set) var status = ""
    @Published private(set) var partial = ""
    @Published private(set) var problem = ""
    private var route: WristAudioRoute?
    private var worker: Task<Void, Never>?
    private var session: String?
    private var playbackEpoch = 0
    private var remoteGeneration = 0
    private var scheduled = 0
    private var clip = Data()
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
                let audio = try await WristAudioRoute.open()
                if Task.isCancelled { audio.close(); throw CancellationError() }
                route = audio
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
                    let nextPoll = clock.now + .milliseconds(95)
                    let pcm = try audio.microphonePacket()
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
                            do { try play(clip) } catch {
                                throw AudioIssue("Couldn’t play the reply on the watch (" + String((error as NSError).code) + ").")
                            }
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

    private func play(_ bytes: Data) throws {
        let audio = try HostedClip.decode(bytes)
        guard let route, let output = route.playbackFormat, let converter = AVAudioConverter(from: audio.format, to: output),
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
        route.player.scheduleBuffer(pcm, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.playbackEpoch == epoch else { return }
                self.scheduled -= 1
            }
        }
        if !route.player.isPlaying { route.player.play() }
    }

    private func advance(to generation: Int) {
        guard generation > remoteGeneration else { return }
        remoteGeneration = generation
        silence()
    }

    private func silence() {
        playbackEpoch += 1; scheduled = 0; clip.removeAll()
        if let player = route?.player, player.isPlaying { player.stop() }
    }

    func dismissProblem() { problem = "" }

    func stop() {
        guard let id = session else { return }
        session = nil; worker?.cancel(); worker = nil
        silence()
        route?.close(); route = nil
        active = false; partial = ""
        if let send { Task { _ = try? await send(["action": "voiceEnd", "session": id]) } }
        send = nil
    }
}
