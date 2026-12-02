import AVFoundation
import XCTest
@testable import BunnyWatch

@MainActor final class WristAudioTests: XCTestCase {
    func testRejectedVoiceModeRecoversAndCanBeReopened() async throws {
        var modes: [WristAudioRoute.Mode] = []
        let route = try await WristAudioRoute.open { mode in
            modes.append(mode)
            if mode == .voiceProcessing { throw NSError(domain: "com.apple.coreaudio.avfaudio", code: -50) }
            return try WristAudioRoute(mode: mode)
        }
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
        let mic = try await WristAudioRoute.open { mode in
            attempts.append(mode)
            if mode != .microphone { throw NSError(domain: NSOSStatusErrorDomain, code: 561210739) }
            return try WristAudioRoute(mode: mode)
        }
        defer { mic.close() }
        XCTAssertEqual(attempts, [.voiceProcessing, .native, .microphone])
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
