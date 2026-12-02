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

    private func verifyInputAndPlayback(_ route: WristAudioRoute) async throws {
        let format = try XCTUnwrap(route.playbackFormat)
        let silent = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
        silent.frameLength = 1024
        silent.floatChannelData?[0].initialize(repeating: 0, count: 1024)
        let played = expectation(description: "The speaker drains a scheduled buffer")
        route.player.scheduleBuffer(silent, completionCallbackType: .dataPlayedBack) { _ in played.fulfill() }
        route.player.play()
        var packet = Data()
        for _ in 0..<40 where packet.isEmpty {
            try await Task.sleep(for: .milliseconds(50))
            packet = try route.microphonePacket()
        }
        XCTAssertGreaterThan(try WristAudio.buffer(packet).frameLength, 0)
        await fulfillment(of: [played], timeout: 3)
    }
}
