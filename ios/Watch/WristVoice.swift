import AVFoundation
import os
import SwiftUI
import WatchKit

private struct AudioIssue: LocalizedError {
    let errorDescription: String?
    let cause: NSError?
    init(_ text: String, cause: NSError? = nil) {
        errorDescription = cause.map { text + " (" + String($0.code) + ")" } ?? text
        self.cause = cause
    }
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

/// Only build the graph after watchOS grants the requested hardware route.
@MainActor final class WristAudioRoute {
    enum Mode: String { case voiceProcessing, native, microphone, speaker }
    private static let log = Logger(subsystem: "com.carterwatts.assistant.watchkitapp", category: "voice")
    let mode: Mode
    private let engine: AVAudioEngine
    let player: AVAudioPlayerNode?
    private var closed = false
    private var capture: WristMicrophone?
    private static weak var sessionOwner: WristAudioRoute?
    private(set) var playbackFormat: AVAudioFormat?

    static func open(attempt: @MainActor (Mode) throws -> WristAudioRoute = { try WristAudioRoute(mode: $0) }) async throws -> WristAudioRoute {
        for mode in [Mode.voiceProcessing, .native, .microphone] {
            try Task.checkCancellation()
            do {
                let route = try attempt(mode)
                do {
                    try await route.waitForInput()
                    return route
                } catch {
                    route.close()
                    throw error
                }
            } catch {
                try Task.checkCancellation()
                let cause = (error as? AudioIssue)?.cause ?? error as NSError
                log.notice("Watch audio \(mode.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public), \(cause.domain, privacy: .public) \(cause.code)")
                if mode == .microphone { throw error }
                if cause.code == AVAudioSession.ErrorCode.expiredSession.rawValue {
                    try await Task.sleep(for: .milliseconds(350))
                    try await waitForForeground()
                }
            }
        }
        throw AudioIssue("Watch audio is unavailable.")
    }

    static func waitForForeground() async throws {
        for _ in 0..<60 {
            try Task.checkCancellation()
            if WKApplication.shared().applicationState == .active { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw AudioIssue("Open Bunny Man on your watch to start talking.")
    }

    func waitForInput() async throws {
        var restarted = false
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(50))
            if !engine.isRunning {
                guard !restarted else { break }
                restarted = true
                try engine.start()
            }
            if capture?.hasSamples == true { return }
        }
        throw AudioIssue("The watch microphone didn’t deliver any audio.")
    }

    init(mode: Mode) throws {
        self.mode = mode
        let session = AVAudioSession.sharedInstance()
        var stage: String
        switch mode {
        case .voiceProcessing, .native: stage = "start two-way watch audio"
        case .microphone: stage = "start recording on the watch"
        case .speaker: stage = "start playback on the watch"
        }
        do {
            switch mode {
            case .voiceProcessing: try session.setCategory(.playAndRecord, mode: .voiceChat)
            case .native: try session.setCategory(.playAndRecord, mode: .default)
            case .microphone: try session.setCategory(.record)
            case .speaker: try session.setCategory(.playback)
            }
            stage = "activate watch audio"
            try session.setActive(true)
        } catch {
            throw AudioIssue("Couldn’t " + stage + ".", cause: error as NSError)
        }
        engine = AVAudioEngine()
        player = mode == .microphone ? nil : AVAudioPlayerNode()
        Self.sessionOwner = self

        do {
            if mode != .speaker {
                stage = "start the watch microphone"
                let input = engine.inputNode
                if mode == .voiceProcessing { try input.setVoiceProcessingEnabled(true) }
                let hardware = input.inputFormat(forBus: 0)
                let source = input.outputFormat(forBus: 0)
                guard hardware.sampleRate > 0, hardware.channelCount > 0,
                      source.sampleRate > 0, source.channelCount > 0 else {
                    throw AudioIssue("The watch microphone has no active input.")
                }
                let mic = try WristMicrophone(source: source)
                input.installTap(onBus: 0, bufferSize: 1024, format: nil) { frame, _ in mic.append(frame) }
                capture = mic
            }
            if let player {
                stage = "start the watch speaker"
                let rate = engine.outputNode.outputFormat(forBus: 0).sampleRate
                guard rate > 0, let output = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else {
                    throw AudioIssue("The watch has no active speaker or headphones.")
                }
                playbackFormat = output
                engine.attach(player)
                engine.connect(player, to: engine.mainMixerNode, format: output)
            }
            engine.prepare()
            try engine.start()
        } catch {
            close()
            if error is AudioIssue { throw error }
            throw AudioIssue("Couldn’t " + stage + ".", cause: error as NSError)
        }
    }

    func microphonePacket() throws -> Data {
        guard engine.isRunning, let capture else { throw AudioIssue("The watch microphone stopped. Tap Talk to reconnect.") }
        return try capture.take()
    }

    func close() {
        guard !closed else { return }
        closed = true
        if let player, player.isPlaying { player.stop() }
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
    @Published private(set) var canInterruptByTap = false
    private var interruptRequested = false
    private var playbackEpoch = 0
    private var remoteGeneration = 0
    private var scheduled = 0
    private var clip = Data()
    private var observers: [NSObjectProtocol] = []

    init() {
        observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue else { return }
            Task { @MainActor in
                guard let self, self.route != nil else { return }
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
                try await WristAudioRoute.waitForForeground()
                let permission = AVAudioApplication.shared.recordPermission
                if permission != .granted {
                    guard permission == .undetermined, await AVAudioApplication.requestRecordPermission() else {
                        throw AudioIssue("Allow Bunny Man to use the microphone in your watch’s privacy settings.")
                    }
                    try await WristAudioRoute.waitForForeground()
                }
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
                    guard let current = route else { throw CancellationError() }
                    let interrupt = interruptRequested
                    interruptRequested = false
                    let pcm = current.mode == .speaker ? Data() : try current.microphonePacket()
                    if current.mode == .speaker || !pcm.isEmpty { lastInput = Date() }
                    guard Date().timeIntervalSince(lastInput) < 4 else { throw AudioIssue("The watch microphone is silent. Tap Talk to reconnect.") }
                    seq += 1
                    let reply = try await chat.call(["action": "voiceAudio", "session": id, "seq": seq, "pcm": pcm,
                                                     "playing": scheduled > 0, "interrupt": interrupt, "canPlay": !interrupt && scheduled < 2])
                    try Task.checkCancellation()
                    guard let next = reply["generation"] as? Int else { throw AudioIssue("Update Bunny Man on your iPhone.") }
                    // An out-of-band interruption can arrive before an older packet reply.
                    guard next >= remoteGeneration, !interruptRequested else { continue }
                    advance(to: next)
                    if let bytes = reply["audio"] as? Data {
                        guard clip.count + bytes.count <= 5_000_000 else { throw URLError(.dataLengthExceedsMaximum) }
                        clip.append(bytes)
                        if reply["complete"] as? Bool == true {
                            if current.mode == .microphone {
                                current.close()
                                route = try WristAudioRoute(mode: .speaker)
                                canInterruptByTap = true
                            }
                            do { try play(clip) } catch {
                                throw AudioIssue("Couldn’t play the reply on the watch (" + String((error as NSError).code) + ").")
                            }
                            clip.removeAll(keepingCapacity: true)
                        }
                    }
                    if current.mode == .speaker, interrupt || (scheduled == 0 && clip.isEmpty && reply["audio"] == nil && reply["thinking"] as? Bool != true) {
                        current.close()
                        let mic = try WristAudioRoute(mode: .microphone)
                        route = mic
                        try await mic.waitForInput()
                        try Task.checkCancellation()
                        canInterruptByTap = false
                        lastInput = Date()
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
        guard let route, let player = route.player, let output = route.playbackFormat, let converter = AVAudioConverter(from: audio.format, to: output),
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
        if let player = route?.player, player.isPlaying { player.stop() }
    }

    func interruptPlayback() {
        guard canInterruptByTap else { return }
        silence()
        interruptRequested = true
        canInterruptByTap = false
    }

    func dismissProblem() { problem = "" }

    func stop() {
        guard let id = session else { return }
        session = nil; worker?.cancel(); worker = nil
        silence()
        route?.close(); route = nil
        interruptRequested = false; canInterruptByTap = false
        active = false; partial = ""
        if let send { Task { _ = try? await send(["action": "voiceEnd", "session": id]) } }
        send = nil
    }
}
