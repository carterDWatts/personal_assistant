import AVFoundation
import XCTest
@testable import BunnyWatch

@MainActor final class NetworkVoiceTests: XCTestCase {
    func testWatchSubmitsAndInterruptsWithoutPhoneRelay() async throws {
        try await conversation(recognizerURL: nil)
    }

    func testNearbyPhoneAcceptsLiveAudioOnThePairedLink() async throws {
        guard ProcessInfo.processInfo.environment["WATCH_TEST_PAIRED_PHONE"] == "1" else {
            throw XCTSkip("Run beside a paired iPhone simulator with Bunny Man open in sample mode.")
        }
        let chat = WatchChat()
        let session = UUID().uuidString
        try await chat.awaitConnection()
        _ = try await chat.call(["action": "voiceStart", "session": session])
        defer { Task { _ = try? await chat.call(["action": "voiceEnd", "session": session]) } }
        XCTAssertEqual(chat.voicePacketInterval, 95)
        let response = try await chat.call(["action": "voiceAudio", "session": session, "seq": 1,
                                            "pcm": Data(count: 3200), "canPlay": true, "captureReady": true])
        XCTAssertEqual(response["generation"] as? Int, 0)
    }

    func testRecordedSpeechAgainstNetworkRecognizer() async throws {
        guard let raw = ProcessInfo.processInfo.environment["WATCH_TEST_ASR_URL"], let url = URL(string: raw) else {
            throw XCTSkip("Set WATCH_TEST_ASR_URL to a test recognizer.")
        }
        try await conversation(recognizerURL: url)
    }

    private func conversation(recognizerURL: URL?) async throws {
        let bundle = Bundle(for: Self.self)
        let sound = try Data(contentsOf: XCTUnwrap(bundle.url(forResource: "voice-british", withExtension: "m4a")))
        let audioURL = "data:audio/mp4;base64," + sound.base64EncodedString()
        var submitted: [String] = [], turns: [String] = []
        var sampleTranscript = "", endpoint = false, seq = 0
        let id = UUID().uuidString
        let link = WatchNetworkVoice(session: id, request: { action, args in
            switch action {
            case "bootstrap": return ["cursor":0, "capabilities":["speech":true], "host":["online":true]]
            case "submit":
                XCTAssertEqual(args["voice"] as? String,"british")
                submitted.append(try XCTUnwrap(args["text"] as? String))
                turns.append(UUID().uuidString)
                return ["turn_id":turns.last!]
            case "events":
                let turn = try XCTUnwrap(args["turn_id"] as? String)
                let first = Int(args["after"] as? Int64 ?? 0) + 1
                let payloads: [[String:Any]] = [["type":"speech","url":audioURL,"text":"Hello, good morning."],
                                               ["type":"end","status":"completed"],["type":"speech_end"]]
                return ["events":payloads.enumerated().map { ["cursor":first+$0.offset,"turn_id":turn,"payload":$0.element] as [String:Any] }]
            case "start","audio","end":
                guard let url = recognizerURL else {
                    return action == "audio" ? ["text":sampleTranscript,"final":endpoint] : ["ready":true]
                }
                var payload = args
                payload["device"] = id
                payload["action"] = action
                var req = URLRequest(url:url)
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField:"Content-Type")
                req.httpBody = try JSONSerialization.data(withJSONObject:payload)
                let (data, response) = try await URLSession.shared.data(for:req)
                XCTAssertEqual((response as? HTTPURLResponse)?.statusCode,200)
                return try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
            default: throw WristReplyError("Unexpected request " + action)
            }
        }, preferences:["voice":"british"])
        try await link.start()
        defer { link.stop() }
        var speaking = false, generations: [Int] = [], playback = Data()
        var interrupted = false
        for (index, fixture) in ["input","interrupt","input"].enumerated() {
            let file = try AVAudioFile(forReading: XCTUnwrap(bundle.url(forResource:fixture,withExtension:"wav")),
                                       commonFormat:.pcmFormatInt16,interleaved:false)
            let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:UInt32(file.length)))
            try file.read(into:buf)
            var pcm = Data(bytes:try XCTUnwrap(buf.int16ChannelData?[0]),count:Int(buf.frameLength)*2)
            pcm.append(Data(count:160000))
            var delivered = false
            for offset in stride(from:0,to:pcm.count,by:6400) {
                seq += 1
                sampleTranscript = offset < 32000 ? (fixture == "input" ? "please say one short greeting" : "wait a moment please") : ""
                endpoint = offset == 25600
                let response = try await link.exchange(["seq":seq,"pcm":pcm.subdata(in:offset..<min(pcm.count,offset+6400)),
                                                       "canPlay":true,"playing":speaking])
                let generation = try XCTUnwrap(response["generation"] as? Int)
                if speaking, generation > generations.last ?? 0 { speaking = false; interrupted = true }
                if let bytes = response["audio"] as? Data { playback.append(bytes) }
                if response["complete"] as? Bool == true {
                    XCTAssertEqual(playback,sound)
                    XCTAssertGreaterThan(try HostedClip.decode(playback).frameLength,0)
                    playback.removeAll(); speaking = index == 0
                    generations.append(generation); delivered = true; break
                }
                try await Task.sleep(for:.milliseconds(20))
            }
            XCTAssertTrue(delivered, "No spoken response on turn " + String(index + 1))
        }
        XCTAssertEqual(submitted.count,3)
        XCTAssertTrue(interrupted)
        XCTAssertTrue(submitted.first?.lowercased().contains("short greeting") == true)
    }
}
