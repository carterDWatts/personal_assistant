import AVFoundation
import XCTest
@testable import BunnyWatch

@MainActor final class WristAudioTests: XCTestCase {
    func testRejectedVoiceModeRecoversAndCanBeReopened() async throws {
        var modes: [WristAudioRoute.Mode] = []
        let route = try await WristAudioRoute.open(attempt: { mode in
            modes.append(mode)
            if mode == .voiceProcessing { throw NSError(domain: "com.apple.coreaudio.avfaudio", code: -50) }
            return try WristAudioRoute(mode: mode)
        })
        defer { route.close() }
        XCTAssertEqual(modes, [.voiceProcessing, .native])
        try await verifyInputAndPlayback(route)
        route.close()

        let reopened = try await WristAudioRoute.open()
        defer { reopened.close() }
        try await verifyInputAndPlayback(reopened)
    }

    func testExpiredDuplexSessionFallsBackToSeparateInputAndOutput() async throws {
        var attempts: [WristAudioRoute.Mode] = []
        let mic = try await WristAudioRoute.open(renew: {}) { mode in
            attempts.append(mode)
            if mode != .microphone { throw NSError(domain: NSOSStatusErrorDomain, code: 561210739) }
            return try WristAudioRoute(mode: mode)
        }
        defer { mic.close() }
        XCTAssertEqual(attempts, [.voiceProcessing, .voiceProcessing, .native, .microphone])
        XCTAssertNil(mic.player)
        XCTAssertFalse(try mic.microphonePacket().isEmpty)
        mic.close()

        let speaker = try WristAudioRoute(mode: .speaker)
        defer { speaker.close() }
        try await verifySpeaker(speaker)
        speaker.close()

        let next = try WristAudioRoute(mode: .microphone)
        defer { next.close() }
        try await next.waitForInput()
        XCTAssertFalse(try next.microphonePacket().isEmpty)
    }

    func testTransientExpiryRetriesHandsFreeBeforeChangingMode() async throws {
        var attempts: [WristAudioRoute.Mode] = []
        let route = try await WristAudioRoute.open(attempt: { mode in
            attempts.append(mode)
            if attempts.count == 1 { throw NSError(domain: NSOSStatusErrorDomain, code: 561210739) }
            return try WristAudioRoute(mode: .native)
        })
        defer { route.close() }
        XCTAssertEqual(Array(attempts.prefix(2)), [.voiceProcessing, .voiceProcessing])
        XCTAssertNotNil(route.player)
        try await verifyInputAndPlayback(route)
    }

    func testPersistentExpiryOpensSystemRecorderAndCanBeCancelled() async throws {
        var attempts: [WristAudioRoute.Mode] = []
        let voice = WristVoice {
            try await WristAudioRoute.open(renew: {}) { mode in
                attempts.append(mode)
                throw NSError(domain: NSOSStatusErrorDomain, code: 561210739)
            }
        }
        let chat = WatchChat()
        voice.start(using: chat)
        defer { voice.stop() }
        for _ in 0..<50 where voice.status != "Watch recorder" && voice.active {
            try await Task.sleep(for: .milliseconds(100))
        }
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(attempts, [.voiceProcessing, .voiceProcessing, .native, .microphone])
        XCTAssertEqual(voice.status, "Watch recorder")
        XCTAssertTrue(voice.active, voice.problem)
        voice.stop()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(voice.active)
        XCTAssertTrue(voice.problem.isEmpty)
    }

    func testSystemPlayerFileContainsEveryClipAndIsRemovedAfterUse() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: source) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let sample = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8000))
        sample.frameLength = 8000
        let values = try XCTUnwrap(sample.floatChannelData?[0])
        for i in 0..<8000 { values[i] = 0.005 * sin(Float(i) * 0.15) }
        do {
            let file = try AVAudioFile(forWriting: source, settings: format.settings)
            try file.write(from: sample)
        }
        let bytes = try Data(contentsOf: source)
        var ended = 0
        var submitted = 0
        var url: URL!
        do {
            let recording = Data(repeating: 7, count: WristAudio.packetLimit + 20)
            var uploaded = Data()
            let reply = try await WristSystemVoice.reply(to: recording) { request in
                switch request["action"] as? String {
                case "voiceRecordedStart":
                    submitted += 1
                    return ["ready": true]
                case "voiceAudio":
                    let seq = try XCTUnwrap(request["seq"] as? Int)
                    if let chunk = request["recording"] as? Data {
                        uploaded.append(chunk)
                        XCTAssertEqual(request["endRecording"] as? Bool, seq == 2)
                    }
                    let half = bytes.count / 2
                    let complete = seq.isMultiple(of: 2)
                    return ["audio": complete ? Data(bytes.suffix(from: half)) : Data(bytes.prefix(half)),
                            "complete": complete, "finished": seq == 4]
                case "voiceEnd": ended += 1; return [:]
                default: throw URLError(.badServerResponse)
                }
            }
            XCTAssertEqual(uploaded, recording)
            url = reply.url
            let audio = try AVAudioFile(forReading: url)
            XCTAssertEqual(Double(audio.length) / audio.processingFormat.sampleRate, 1, accuracy: 0.1)

            let system = WristSystemVoice()
            let playback = Task { try await system.play(reply.url) }
            try await Task.sleep(for: .milliseconds(600))
            system.dismiss()
            do { try await playback.value } catch is CancellationError {}

        }
        XCTAssertEqual(submitted, 1)
        XCTAssertEqual(ended, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    private func verifyInputAndPlayback(_ route: WristAudioRoute) async throws {
        try await verifySpeaker(route)
        XCTAssertGreaterThan(try WristAudio.buffer(route.microphonePacket()).frameLength, 0)
    }

    private func verifySpeaker(_ route: WristAudioRoute) async throws {
        let format = try XCTUnwrap(route.playbackFormat)
        let silent = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
        silent.frameLength = 1024
        silent.floatChannelData?[0].initialize(repeating: 0, count: 1024)
        let played = expectation(description: "The speaker drains a scheduled buffer")
        let player = try XCTUnwrap(route.player)
        player.scheduleBuffer(silent, completionCallbackType: .dataPlayedBack) { _ in played.fulfill() }
        player.play()
        await fulfillment(of: [played], timeout: 3)
    }
}
