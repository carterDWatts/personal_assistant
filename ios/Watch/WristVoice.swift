import AVFoundation
import SwiftUI
import WatchKit

private struct AudioIssue: LocalizedError {
    let errorDescription: String?
    let cause: NSError?
    let stage: String
    init(_ text: String, cause: NSError? = nil) {
        stage = text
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
        if overrun { throw AudioIssue("The connection fell behind the microphone.") }
        let count = min(samples.count, WristAudio.packetLimit)
        let packet = Data(samples.prefix(count))
        samples.removeFirst(count)
        return packet
    }
}

/// Only build the graph after watchOS grants the requested hardware route.
@MainActor final class WristAudioRoute {
    enum Mode: String, CaseIterable { case voiceProcessing, native }
    let mode: Mode
    fileprivate let engine = AVAudioEngine()
    let player = AVAudioPlayerNode()
    private var closed = false
    private var capture: WristMicrophone?
    private(set) var playbackFormat: AVAudioFormat?

    static func open(attempt: @MainActor (Mode) async throws -> WristAudioRoute = { try await make($0) }) async throws -> WristAudioRoute {
        // Start the built-in duplex route before asking watchOS for voice-processing I/O.
        // A media-server failure invalidates both modes. Let session recovery own that retry.
        do { return try await attempt(.native) }
        catch {
            try Task.checkCancellation()
            let code = (error as? AudioIssue)?.cause?.code ?? (error as NSError).code
            guard code == -50 || (error as? AudioIssue)?.stage == "input" else { throw error }
            return try await attempt(.voiceProcessing)
        }
    }

    static func make(_ mode: Mode) async throws -> WristAudioRoute {
        let session = AVAudioSession.sharedInstance()
        let requestedMode: AVAudioSession.Mode = mode == .voiceProcessing ? .voiceChat : .default
        func configure() throws {
            if session.category != .playAndRecord || session.mode != requestedMode {
                do { try session.setCategory(.playAndRecord, mode: requestedMode) }
                catch { throw AudioIssue("configure", cause: error as NSError) }
            }
            do { try session.setActive(true) }
            catch { throw AudioIssue("activate", cause: error as NSError) }
        }
        do { try configure() }
        catch let issue as AudioIssue where Int64(issue.cause?.code ?? 0) == Int64(AVAudioSession.ErrorCode.expiredSession.rawValue) {
            // When watchOS expires a session it can reject even a category change.
            // Reacquire the session before configuring the new audio graph.
            do {
                let active = try await session.activate(options: [])
                guard active else { throw issue }
            } catch { throw AudioIssue("activate", cause: (error as? AudioIssue)?.cause ?? error as NSError) }
            try Task.checkCancellation()
            try configure()
        }
        try Task.checkCancellation()
        let route = try WristAudioRoute(mode: mode)
        do {
            try await route.waitForInput()
            return route
        } catch { route.close(); throw error }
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
        throw AudioIssue("frames")
    }

    private init(mode: Mode) throws {
        self.mode = mode
        do {
            let input = engine.inputNode
            if mode == .voiceProcessing { try input.setVoiceProcessingEnabled(true) }
            let source = input.outputFormat(forBus: 0)
            let hardware = input.inputFormat(forBus: 0)
            guard source.sampleRate > 0, source.channelCount > 0,
                  hardware.sampleRate > 0, hardware.channelCount > 0 else { throw AudioIssue("input") }
            let mic = try WristMicrophone(source: source)
            input.installTap(onBus: 0, bufferSize: 1024, format: nil) { frame, _ in mic.append(frame) }
            capture = mic
            let rate = engine.outputNode.outputFormat(forBus: 0).sampleRate
            guard rate > 0, let output = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else {
                throw AudioIssue("output")
            }
            playbackFormat = output
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: output)
            engine.prepare()
            try engine.start()
        } catch {
            close()
            if error is AudioIssue { throw error }
            throw AudioIssue("engine", cause: error as NSError)
        }
    }

    func microphonePacket() throws -> Data {
        guard engine.isRunning, let capture else { throw AudioIssue("stalled") }
        return try capture.take()
    }

    func close() {
        guard !closed else { return }
        closed = true
        player.stop()
        engine.stop()
        if capture != nil {
            engine.inputNode.removeTap(onBus: 0)
            capture = nil
        }
    }
}

@MainActor protocol WristVoiceLink: AnyObject {
    var onPlaybackInterrupted: ((String, Int) -> Void)? { get set }
    var voicePacketInterval: Int { get }
    func awaitConnection() async throws
    func call(_ request: [String: Any]) async throws -> [String: Any]
    func reportAudio(session: String, stage: String, code: Int)
}

extension WristVoiceLink { var voicePacketInterval: Int { 95 } }

@MainActor final class WristVoice: ObservableObject {
    @Published private(set) var active = false
    @Published private(set) var status = ""
    @Published private(set) var partial = ""
    @Published private(set) var problem = ""
    private let openInput: @MainActor () async throws -> WristAudioRoute
    private var route: WristAudioRoute?
    private var recovery: Task<Void, Never>?
    private var worker: Task<Void, Never>?
    private weak var link: WristVoiceLink?
    private var session: String?
    private var linkStarted = false
    private var permissionGranted = false
    private var interrupted = false
    private var lastMediaReset: ContinuousClock.Instant?
    private var mediaLost = false
    private var lastInput = ContinuousClock.now
    private var playbackEpoch = 0
    private var remoteGeneration = 0
    private var scheduled = 0
    private var clips: [Data] = []
    private var fragment = Data()
    private var observers: [NSObjectProtocol] = []

    init(openInput: @escaping @MainActor () async throws -> WristAudioRoute = { try await WristAudioRoute.open() }) {
        self.openInput = openInput
        observe(AVAudioSession.interruptionNotification) { voice, note in
            guard let value = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
            voice.interrupted = value == AVAudioSession.InterruptionType.began.rawValue
            voice.rebuild("interruption")
        }
        observe(AVAudioSession.mediaServicesWereLostNotification) { voice, _ in
            voice.mediaLost = true
            voice.rebuild("mediaLost")
        }
        observe(AVAudioSession.mediaServicesWereResetNotification) { voice, _ in
            voice.mediaLost = false
            voice.lastMediaReset = .now
            voice.rebuild("mediaReset")
        }
        observe(.AVAudioEngineConfigurationChange) { voice, note in
            guard let engine = note.object as? AVAudioEngine, engine === voice.route?.engine else { return }
            voice.rebuild("configuration")
        }
    }

    private func observe(_ name: Notification.Name, action: @escaping @MainActor (WristVoice, Notification) -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated { if let self, self.active { action(self, note) } }
        })
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    func start(using chat: WristVoiceLink) {
        guard !active else { return }
        let id = UUID().uuidString
        active = true; problem = ""; partial = ""; status = "Starting…"
        session = id; link = chat; remoteGeneration = 0
        chat.onPlaybackInterrupted = { [weak self] interrupted, generation in
            guard let self, self.session == interrupted else { return }
            self.advance(to: generation)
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
                permissionGranted = true
                recover()
                if route != nil { status = "Connecting…" }
                try await chat.awaitConnection()
                try Task.checkCancellation()
                linkStarted = true
                _ = try await chat.call(["action": "voiceStart", "session": id])
                var seq = 0
                let clock = ContinuousClock()
                while true {
                    try Task.checkCancellation()
                    let nextPoll = clock.now + .milliseconds(chat.voicePacketInterval)
                    var pcm = Data()
                    if let route {
                        do {
                            pcm = try route.microphonePacket()
                            if !pcm.isEmpty { lastInput = clock.now }
                            if clock.now - lastInput > .seconds(4) { rebuild("stalled") }
                        } catch { rebuild("stalled", error: error) }
                    }
                    seq += 1
                    let packet: [String: Any] = ["action": "voiceAudio", "session": id, "seq": seq, "pcm": pcm,
                                                  "resume": true, "captureReady": route != nil, "playing": scheduled > 0, "canPlay": route != nil && clips.count < 2]
                    let reply = try await chat.call(packet)
                    try Task.checkCancellation()
                    if reply["needsStart"] as? Bool == true {
                        status = "Reconnecting…"
                        report("link")
                        silence(); remoteGeneration = 0; partial = ""
                        _ = try await chat.call(["action": "voiceStart", "session": id])
                        seq = 0
                        continue
                    }
                    guard let next = reply["generation"] as? Int else { throw AudioIssue("Update Bunny Man on your iPhone.") }
                    if next >= remoteGeneration {
                        advance(to: next)
                        if let bytes = reply["audio"] as? Data {
                            guard fragment.count + bytes.count <= 5_000_000 else { throw URLError(.dataLengthExceedsMaximum) }
                            fragment.append(bytes)
                            if reply["complete"] as? Bool == true {
                                clips.append(fragment)
                                fragment = Data()
                                try schedulePlayback()
                            }
                        }
                        partial = reply["partial"] as? String ?? ""
                        if route != nil {
                            status = !partial.isEmpty ? "Listening" : scheduled > 0 ? "Speaking" : reply["thinking"] as? Bool == true ? "Thinking…" : "Listening"
                        }
                    }
                    if pcm.count < WristAudio.packetLimit && reply["audio"] == nil {
                        try await clock.sleep(until: nextPoll)
                    }
                }
            } catch {
                if session == id {
                    report("ended", error)
                    problem = error.localizedDescription
                    stop()
                }
            }
        }
    }

    private func report(_ stage: String, _ error: Error? = nil) {
        guard let session else { return }
        let code = (error as? AudioIssue)?.cause?.code ?? error.map { ($0 as NSError).code } ?? 0
        link?.reportAudio(session: session, stage: stage, code: code)
    }

    private func rebuild(_ stage: String, error: Error? = nil) {
        report(stage, error)
        recovery?.cancel(); recovery = nil
        playbackEpoch += 1; scheduled = 0
        let old = route
        route = nil
        old?.close()
        recover()
    }

    private func recover() {
        guard let id = session, permissionGranted else { return }
        status = interrupted || mediaLost ? "Waiting for watch audio…" : "Connecting microphone…"
        guard !interrupted, !mediaLost, recovery == nil else { return }
        recovery = Task {
            var delay = 200
            if let reset = lastMediaReset {
                try? await ContinuousClock().sleep(until: reset + .milliseconds(650))
            }
            while !Task.isCancelled && session == id {
                do {
                    try await WristAudioRoute.waitForForeground()
                    let audio = try await openInput()
                    guard !Task.isCancelled, session == id else { audio.close(); return }
                    route = audio
                    lastInput = .now
                    try schedulePlayback()
                    status = linkStarted ? "Listening" : "Connecting…"
                    report("ready")
                    recovery = nil
                    return
                } catch {
                    guard !Task.isCancelled, session == id else { return }
                    let failed = route
                    route = nil; failed?.close()
                    let stage = (error as? AudioIssue)?.stage ?? "engine"
                    report(["activate","configure","frames","input","output","engine"].contains(stage) ? stage : "engine", error)
                    try? await Task.sleep(for: .milliseconds(delay))
                    delay = min(3000, delay * 2)
                }
            }
        }
    }

    private func schedulePlayback() throws {
        guard let route, let output = route.playbackFormat else { return }
        let epoch = playbackEpoch
        while scheduled < clips.count {
            let pcm = try HostedClip.convert(HostedClip.decode(clips[scheduled]), to: output)
            scheduled += 1
            route.player.scheduleBuffer(pcm, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.playbackEpoch == epoch else { return }
                    self.scheduled -= 1
                    self.clips.removeFirst()
                }
            }
        }
        if scheduled > 0 && !route.player.isPlaying { route.player.play() }
    }

    private func advance(to generation: Int) {
        guard generation > remoteGeneration else { return }
        remoteGeneration = generation
        silence()
    }

    private func silence() {
        playbackEpoch += 1; scheduled = 0; clips.removeAll(); fragment.removeAll()
        route?.player.stop()
    }

    func dismissProblem() { problem = "" }

    func stop() {
        guard let id = session else { return }
        session = nil
        worker?.cancel(); worker = nil
        recovery?.cancel(); recovery = nil
        silence()
        let old = route
        route = nil; old?.close()
        try? AVAudioSession.sharedInstance().setActive(false)
        if linkStarted, let link { Task { _ = try? await link.call(["action": "voiceEnd", "session": id]) } }
        link?.onPlaybackInterrupted = nil
        link = nil; linkStarted = false; permissionGranted = false; interrupted = false; mediaLost = false
        active = false; partial = ""
    }
}
