import AVFoundation
import XCTest
@testable import BunnyWatch

@MainActor final class WristAudioTests: XCTestCase {
    func testNativeDuplexRouteKeepsCapturingDuringPlayback() async throws {
        var modes: [WristAudioRoute.Mode] = []
        let route = try await WristAudioRoute.open { mode in
            modes.append(mode)
            return try await WristAudioRoute.make(mode)
        }
        defer { route.close() }
        XCTAssertEqual(modes, [.native])
        try await verifyInputAndPlayback(route)
    }

    func testMediaServerFailureWaitsForRecoveryInsteadOfSwitchingModes() async {
        var attempts = 0
        do {
            _ = try await WristAudioRoute.open { _ in
                attempts += 1
                throw NSError(domain: NSOSStatusErrorDomain, code: 1836282486)
            }
            XCTFail("Expected the media-service error")
        } catch { XCTAssertEqual((error as NSError).code, 1836282486) }
        XCTAssertEqual(attempts, 1)
    }

    func testExpiredSessionAndInterruptedMicrophoneRecoverWithoutAnotherStart() async throws {
        let link = TestPhone()
        var attempts = 0
        let voice = WristVoice {
            attempts += 1
            if attempts < 3 { throw NSError(domain: NSOSStatusErrorDomain, code: 561210739) }
            return try await WristAudioRoute.make(.native)
        }
        voice.start(using: link)
        defer { voice.stop() }
        try await wait { link.samples > 0 }
        let starts = link.starts
        XCTAssertEqual(starts.count, 1)
        XCTAssertTrue(link.stages.contains("engine"))
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        let samples = link.samples, polls = link.polls
        try await wait { link.polls > polls + 3 }
        XCTAssertEqual(link.samples, samples)
        XCTAssertTrue(voice.active)
        XCTAssertEqual(attempts, 3)
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue])
        try await wait { link.samples > samples }
        let afterResume = link.samples
        NotificationCenter.default.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        try await wait { link.samples > afterResume }
        XCTAssertEqual(link.starts, starts)
        XCTAssertEqual(link.ends, 0)
        XCTAssertTrue(voice.problem.isEmpty)
    }

    func testPhoneRestartRejoinsWithTheSameConversationAndFreshPacketSequence() async throws {
        let link = TestPhone()
        let voice = WristVoice { try await WristAudioRoute.make(.native) }
        voice.start(using: link)
        defer { voice.stop() }
        try await wait { link.samples > 0 }
        let first = try XCTUnwrap(link.starts.first)
        link.restart = true
        try await wait { link.starts.count == 2 && link.polls > 1 }
        XCTAssertEqual(link.starts, [first, first])
        XCTAssertEqual(link.ends, 0)
        XCTAssertTrue(voice.active)
    }

    func testEndingWhileMicrophoneIsUnavailableCancelsRecovery() async throws {
        let link = TestPhone()
        var attempts = 0
        let voice = WristVoice {
            attempts += 1
            throw NSError(domain: NSOSStatusErrorDomain, code: 561210739)
        }
        voice.start(using: link)
        try await wait { attempts == 2 }
        XCTAssertTrue(voice.active)
        voice.stop()
        let count = attempts
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertEqual(attempts, count)
        XCTAssertFalse(voice.active)
        XCTAssertEqual(link.ends, 1)
    }

    private func wait(_ condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(12)
        while !condition() {
            if clock.now >= deadline { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(40))
        }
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

@MainActor private final class TestPhone: WristVoiceLink {
    var onPlaybackInterrupted: ((String, Int) -> Void)?
    var starts: [String] = []
    var restart = false
    var stages: [String] = []
    var ends = 0, polls = 0, samples = 0

    func reportAudio(session: String, stage: String, code: Int) { stages.append(stage) }
    func awaitConnection() async throws {}
    func call(_ request: [String: Any]) async throws -> [String: Any] {
        switch request["action"] as? String {
        case "voiceStart":
            starts.append(try XCTUnwrap(request["session"] as? String)); polls = 0
        case "voiceEnd": ends += 1
        case "voiceAudio":
            XCTAssertEqual(request["session"] as? String, starts.last)
            polls += 1
            XCTAssertEqual(request["seq"] as? Int, polls)
            if restart { restart = false; return ["needsStart": true] }
            if let data = request["pcm"] as? Data, !data.isEmpty { samples += 1 }
        default: XCTFail("Unexpected watch action")
        }
        return ["generation": 0]
    }
}
