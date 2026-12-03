import AVFoundation
import XCTest
@testable import Assistant

@MainActor final class WatchVoiceTests: XCTestCase {
    private func recording(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "wav"))
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        XCTAssertEqual(file.processingFormat, WristAudio.format)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(file.length)))
        try file.read(into: buffer)
        return Data(bytes: try XCTUnwrap(buffer.int16ChannelData?[0]), count: Int(buffer.frameLength) * 2)
    }

    func testPairedAudioUsesSelectedVoiceAndAcceptsNextTurnDuringPlayback() async throws {
        try await verifyConversation(tapToInterrupt: false)
    }

    func testRecordOnlyWatchCanInterruptAndContinueWithTheSelectedVoice() async throws {
        try await verifyConversation(tapToInterrupt: true)
    }

    private func verifyConversation(tapToInterrupt: Bool) async throws {
        let key = "hostedVoice"
        let oldVoice = UserDefaults.standard.string(forKey: key)
        UserDefaults.standard.set("british", forKey: key)
        defer { UserDefaults.standard.set(oldVoice, forKey: key) }

        let expected = try Data(contentsOf: XCTUnwrap(Bundle.main.url(forResource: "voice-british", withExtension: "m4a")))
        let relay = MockTransport()
        let session = WatchVoiceConversation(id: UUID().uuidString, relay: relay)
        var interruptedGenerations: [Int] = []
        session.onPlaybackInterrupted = { interruptedGenerations.append($0) }
        defer { session.stop(); relay.close() }
        try await session.start()

        let first = try recording("input")
        var input = first
        let interruption = try recording("interrupt")
        var reply = Data(), heardReplies = 0, playing = false
        var firstGeneration: Int?
        var unavailablePackets = 3
        var interruptNextPacket = false
        var clearedPlayback = false
        let clock = ContinuousClock()
        var deadline = clock.now
        for seq in 1...350 {
            let captureReady = unavailablePackets == 0
            if !captureReady { unavailablePackets -= 1 }
            let count = captureReady ? min(input.count, 2560) : 0 // 80 ms of watch microphone audio
            var packet = Data(input.prefix(count))
            input.removeFirst(count)
            packet.append(Data(count: 2560 - count))
            let request: [String: Any] = ["seq": seq, "pcm": interruptNextPacket || !captureReady ? Data() : packet, "captureReady": captureReady,
                                          "playing": playing, "canPlay": !interruptNextPacket, "interrupt": interruptNextPacket]
            let response = try session.exchange(request)
            if response["audio"] != nil {
                let retry = try session.exchange(request)
                XCTAssertEqual(retry["audio"] as? Data, response["audio"] as? Data)
            }
            interruptNextPacket = false
            let generation = try XCTUnwrap(response["generation"] as? Int)
            if let firstGeneration, playing, generation > firstGeneration {
                clearedPlayback = true
                playing = false
                if tapToInterrupt { input = interruption }
            }
            if let fragment = response["audio"] as? Data { reply.append(fragment) }
            if response["complete"] as? Bool == true {
                XCTAssertEqual(reply, expected)
                XCTAssertGreaterThan(try HostedClip.decode(reply).frameLength, 0)
                heardReplies += 1
                if heardReplies == 2 && !tapToInterrupt {
                    playing = false
                    unavailablePackets = 4
                    input = first
                    reply.removeAll()
                    continue
                }
                if heardReplies >= 2 { break }
                firstGeneration = generation
                reply.removeAll()
                playing = true
                if tapToInterrupt { interruptNextPacket = true } else { input = interruption }
            }
            deadline += .milliseconds(80)
            try await clock.sleep(until: deadline)
        }
        XCTAssertEqual(heardReplies, tapToInterrupt ? 2 : 3)
        XCTAssertTrue(clearedPlayback)
        XCTAssertEqual(interruptedGenerations.count, 1)
        let boot = try await relay.clientRequest("bootstrap", [:])
        let turns = (boot["history"] as? [[String: Any]])?.filter { $0["role"] as? String == "user" }
        XCTAssertEqual(turns?.count, tapToInterrupt ? 2 : 3)
        XCTAssertTrue((turns?.first?["content"] as? String)?.lowercased().contains("one short greeting") == true)
    }

    func testSavedWatchRecordingReceivesTheSelectedVoiceAndSubmitsOnce() async throws {
        let relay = MockTransport()
        let session = WatchVoiceConversation(id: UUID().uuidString, relay: relay)
        let oldVoice = UserDefaults.standard.string(forKey: "hostedVoice")
        UserDefaults.standard.set("british", forKey: "hostedVoice")
        defer { session.stop(); relay.close(); UserDefaults.standard.set(oldVoice, forKey: "hostedVoice") }
        let expected = try Data(contentsOf: XCTUnwrap(Bundle.main.url(forResource: "voice-british", withExtension: "m4a")))
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "input", withExtension: "wav"))
        // WatchKit produces wideband AAC when given an m4a output URL.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let input = try AVAudioFile(forReading: source)
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: UInt32(input.length)))
        try input.read(into: pcm)
        do {
            let output = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32000])
            try output.write(from: pcm)
        }
        let recording = try Data(contentsOf: url)
        var offset = 0
        try await session.start(recorded: true)
        var audio = Data()
        var finished = false
        for seq in 1...150 {
            var request: [String: Any] = ["seq": seq, "pcm": Data(), "canPlay": true]
            if offset < recording.count {
                let end = min(offset + 4000, recording.count)
                request["recording"] = recording.subdata(in: offset..<end)
                request["endRecording"] = end == recording.count
                offset = end
            }
            let reply = try session.exchange(request)
            if let bytes = reply["audio"] as? Data { audio.append(bytes) }
            if reply["finished"] as? Bool == true { finished = true; break }
            try await Task.sleep(for: .milliseconds(80))
        }
        XCTAssertTrue(finished)
        XCTAssertEqual(audio, expected)
        let boot = try await relay.clientRequest("bootstrap", [:])
        let turns = (boot["history"] as? [[String: Any]])?.filter { $0["role"] as? String == "user" }
        XCTAssertEqual(turns?.count, 1)
        XCTAssertTrue((turns?.first?["content"] as? String)?.lowercased().contains("one short greeting") == true)
    }

    func testInvalidAudioAndMissingPacketsAreRejected() throws {
        XCTAssertThrowsError(try WristAudio.buffer(Data([1])))
        XCTAssertThrowsError(try WristAudio.buffer(Data(count: WristAudio.packetLimit + 2)))
        let session = WatchVoiceConversation(id: UUID().uuidString, relay: MockTransport())
        defer { session.stop() }
        XCTAssertThrowsError(try session.exchange(["seq": 2, "pcm": Data()]))
    }
}
