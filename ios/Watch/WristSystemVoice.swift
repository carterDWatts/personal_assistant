import AVFoundation
import WatchKit

/// WatchKit owns both sheets, so neither requires the app's expired audio session.
@MainActor final class WristSystemVoice {
    private var dismissSheet: (() -> Void)?

    func dismiss() { dismissSheet?() }

    func dictate() async throws -> String? {
        guard let controller = WKApplication.shared().visibleInterfaceController else {
            throw WristSystemError("Open Bunny Man on your watch to dictate.")
        }
        let text: String? = await withCheckedContinuation { continuation in
            var finished = false
            @MainActor func finish(_ text: String?) {
                guard !finished else { return }
                finished = true
                dismissSheet = nil
                continuation.resume(returning: text)
            }
            dismissSheet = { finish(nil); controller.dismissTextInputController() }
            controller.presentTextInputController(withSuggestions: nil, allowedInputMode: .plain) { result in
                let text = result?.first as? String
                Task { @MainActor in finish(text) }
            }
        }
        return text?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func play(_ url: URL) async throws {
        guard let controller = WKApplication.shared().visibleInterfaceController else {
            throw WristSystemError("Your reply is saved in chat. Open Bunny Man to continue.")
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var finished = false
            @MainActor func finish(_ error: Error?) {
                guard !finished else { return }
                finished = true
                dismissSheet = nil
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
            dismissSheet = { finish(CancellationError()); controller.dismissMediaPlayerController() }
            controller.presentMediaPlayerController(with: url, options: [WKMediaPlayerControllerOptionsAutoplayKey: true]) { _, _, error in
                Task { @MainActor in finish(error) }
            }
        }
    }

    /// A phone session starts only after the user accepts their words, and ends before
    /// the player opens. Time spent in either system sheet never trips the phone watchdog.
    static func reply(to text: String, call: ([String: Any]) async throws -> [String: Any]) async throws -> WristReplyFile {
        guard !text.isEmpty, text.count <= 4000 else { throw WristSystemError("Try a shorter message.") }
        let id = UUID().uuidString
        let file = WristReplyFile()
        do {
            let ready = try await call(["action": "voiceDictationStart", "session": id, "text": text])
            guard ready["ready"] as? Bool == true else { throw WristSystemError("Update Bunny Man on your iPhone to continue.") }
            var sequence = 0
            var clip = Data()
            while true {
                try Task.checkCancellation()
                sequence += 1
                let next = try await call(["action": "voiceAudio", "session": id, "seq": sequence,
                                           "pcm": Data(), "playing": false, "canPlay": true])
                try Task.checkCancellation()
                if let bytes = next["audio"] as? Data {
                    guard clip.count + bytes.count <= 5_000_000 else { throw URLError(.dataLengthExceedsMaximum) }
                    clip.append(bytes)
                    if next["complete"] as? Bool == true {
                        try file.append(clip)
                        clip.removeAll(keepingCapacity: true)
                    }
                }
                guard let finished = next["finished"] as? Bool else {
                    throw WristSystemError("Update Bunny Man on your iPhone to continue.")
                }
                if finished { break }
                if next["audio"] == nil { try await Task.sleep(for: .milliseconds(120)) }
            }
            guard clip.isEmpty else { throw URLError(.cannotDecodeContentData) }
            try file.finish()
        } catch {
            _ = try? await call(["action": "voiceEnd", "session": id])
            throw error
        }
        _ = try? await call(["action": "voiceEnd", "session": id])
        return file
    }
}

struct WristSystemError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

/// The system player takes a file URL. Join the hosted voice clips in order and remove
/// the file after playback or any partial failure.
final class WristReplyFile {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("m4a")
    private var writer: AVAudioFile?
    private var frames: Int64 = 0

    func append(_ bytes: Data) throws {
        let pcm = try HostedClip.decode(bytes)
        if writer == nil {
            writer = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 24000,
                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64000
            ])
        }
        guard let writer else { throw URLError(.cannotCreateFile) }
        let converted = try HostedClip.convert(pcm, to: writer.processingFormat)
        frames += Int64(converted.frameLength)
        guard frames <= 24000 * 600 else { throw URLError(.dataLengthExceedsMaximum) }
        try writer.write(from: converted)
    }

    func finish() throws {
        writer = nil
        guard frames > 0 else { throw WristSystemError("Your reply is saved in chat, but its audio didn’t arrive.") }
    }

    deinit {
        writer = nil
        try? FileManager.default.removeItem(at: url)
    }
}

extension HostedClip {
    static func convert(_ audio: AVAudioPCMBuffer, to output: AVAudioFormat) throws -> AVAudioPCMBuffer {
        if audio.format == output { return audio }
        guard let converter = AVAudioConverter(from: audio.format, to: output),
              let pcm = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: UInt32(Double(audio.frameLength) * output.sampleRate / audio.format.sampleRate) + 64)
        else { throw URLError(.cannotDecodeContentData) }
        var supplied = false, error: NSError?
        converter.convert(to: pcm, error: &error) { _, status in
            if supplied { status.pointee = .endOfStream; return nil }
            supplied = true; status.pointee = .haveData; return audio
        }
        guard error == nil, pcm.frameLength > 0 else { throw URLError(.cannotDecodeContentData) }
        return pcm
    }
}
