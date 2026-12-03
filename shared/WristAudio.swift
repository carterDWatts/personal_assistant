import AVFoundation

// The watch streams mono, little-endian 16-bit PCM. Only complete samples cross the link.
enum WristAudio {
    static let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000,
                                      channels: 1, interleaved: false)!
    static let packetLimit = 40_000
    static let recordingLimit = 1_000_000 // One minute of wideband AAC, including container overhead.

    static func buffer(_ bytes: Data) throws -> AVAudioPCMBuffer {
        guard !bytes.isEmpty, bytes.count <= packetLimit, bytes.count.isMultiple(of: 2),
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(bytes.count / 2)),
              let samples = pcm.int16ChannelData?[0] else { throw URLError(.cannotDecodeRawData) }
        pcm.frameLength = pcm.frameCapacity
        _ = bytes.copyBytes(to: UnsafeMutableRawBufferPointer(start: samples, count: bytes.count))
        return pcm
    }
}

enum HostedClip {
    static func bytes(at url: URL, allowFile: Bool = false) async throws -> Data {
        let data: Data
        if url.isFileURL && allowFile {
            data = try Data(contentsOf: url)
        } else if let prefix = ["data:audio/wav;base64,", "data:audio/mp4;base64,"].first(where: url.absoluteString.hasPrefix) {
            let encoded = url.absoluteString.dropFirst(prefix.count)
            guard encoded.count <= 86_000, let decoded = Data(base64Encoded: String(encoded)) else { throw URLError(.cannotDecodeContentData) }
            data = decoded
        } else {
            guard ["https", "http"].contains(url.scheme?.lowercased() ?? "") else { throw URLError(.unsupportedURL) }
            let (downloaded, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
            data = downloaded
        }
        guard !data.isEmpty, data.count <= 5_000_000 else { throw URLError(.dataLengthExceedsMaximum) }
        return data
    }

    static func decode(_ data: Data) throws -> AVAudioPCMBuffer {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try data.write(to: file)
        let audio = try AVAudioFile(forReading: file)
        guard audio.length > 0, Double(audio.length) <= audio.processingFormat.sampleRate * 120,
              let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: UInt32(audio.length)) else {
            throw URLError(.cannotDecodeContentData)
        }
        try audio.read(into: buffer)
        return buffer
    }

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
