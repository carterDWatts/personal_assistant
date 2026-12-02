import Foundation

// Stop playback on tentative speech; cancel generation only for a complete utterance.
struct VoiceTurn {
    private(set) var interrupted = false
    private(set) var pending: String?
    private var cancellationRequested = false

    mutating func pausePlayback(busy: Bool) {
        if busy { interrupted = true }
    }

    mutating func interrupt(busy: Bool) -> Bool {
        guard busy, !cancellationRequested else { return false }
        interrupted = true; cancellationRequested = true
        return true
    }

    mutating func queue(_ text: String) {
        pending = [pending, text].compactMap { $0 }.joined(separator: " ")
    }

    mutating func discardPending() { pending = nil }

    mutating func ready() -> String? {
        interrupted = false; cancellationRequested = false
        defer { pending = nil }
        return pending
    }
}

// Bound synthesis work before the first audio without cutting words apart.
func nextSpeechChunk(_ buffer: inout String, flush: Bool) -> String? {
    let prefix = buffer.prefix(100)
    let punctuation = buffer.firstIndex(where: { ".!?\n".contains($0) })
    let clause = prefix.count >= 40 ? prefix.firstIndex(where: { ",;:".contains($0) }) : nil
    let limit = prefix.count == 100 ? prefix.lastIndex(where: { $0.isWhitespace }) : nil
    if let end = [punctuation, clause, limit].compactMap({ $0 }).min() {
        let next = buffer.index(after: end)
        let chunk = String(buffer[..<next]); buffer.removeSubrange(..<next)
        return chunk
    }
    guard flush, !buffer.isEmpty else { return nil }
    let chunk = buffer; buffer = ""
    return chunk
}

// Catch residual speaker echo after acoustic cancellation, including delayed ASR results.
struct PlaybackEcho {
    private var words: [String] = []
    private var playing = false
    private var endedAt = Date.distantPast

    private func tokens(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    mutating func record(_ text: String, now: Date = Date()) {
        if !playing && now.timeIntervalSince(endedAt) > 2 { words.removeAll() }
        // Include the audible chunk, one prefetched chunk, and delayed echo.
        words = Array((words + tokens(text)).suffix(400))
        playing = true
    }

    mutating func resumed() { playing = true }

    mutating func finished(now: Date = Date()) {
        if playing { endedAt = now; playing = false }
    }

    // Partial recognition often begins with one word from the speaker. Wait for
    // enough evidence to distinguish an interruption before stopping playback.
    func suppressDuringPlayback(_ text: String, final: Bool, now: Date = Date()) -> Bool {
        if matches(text, now: now) { return true }
        guard playing || now.timeIntervalSince(endedAt) <= 1 else { return false }
        let heard = tokens(text)
        let commands: Set<String> = ["stop", "wait", "quiet", "hold on"]
        if commands.contains(heard.joined(separator: " ")) { return false }
        if heard.count < 3 { return !final }
        guard heard.count <= words.count else { return false }
        let tolerance = max(1, heard.count / 4)
        return (0...(words.count - heard.count)).contains { start in
            zip(heard, words[start..<(start + heard.count)]).filter { $0 != $1 }.count <= tolerance
        }
    }

    func isRecent(now: Date = Date()) -> Bool {
        playing || now.timeIntervalSince(endedAt) <= 2
    }

    func matches(_ text: String, now: Date = Date()) -> Bool {
        guard playing || now.timeIntervalSince(endedAt) <= 2 else { return false }
        let heard = tokens(text)
        guard !heard.isEmpty else { return false }
        let tolerance = heard.count >= 5 ? 1 : 0
        for start in words.indices {
            let candidate = words[start...]
            if candidate.count >= heard.count,
               zip(heard, candidate).filter({ $0 != $1 }).count <= tolerance { return true }
            // Recognition sometimes omits a spoken word or inserts a filler. A single gap
            // should not turn the rest of a matching phrase into an interruption.
            guard heard.count >= 5, candidate.first == heard.first else { continue }
            let prefix = zip(heard, candidate).prefix(while: { $0 == $1 }).count
            let rest = heard.dropFirst(prefix)
            let spoken = candidate.dropFirst(prefix)
            if spoken.dropFirst().starts(with: rest) || spoken.starts(with: rest.dropFirst()) { return true }
        }
        return false
    }
}

// Let recognition revise a tentative fragment before it interrupts the speaker.
struct PlaybackInterruption {
    private var firstCandidate: Date?
    mutating func accept(_ text: String, guarded: Bool, final: Bool, now: Date = Date()) -> Bool {
        guard guarded else { firstCandidate = nil; return true }
        let words = text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let command = words.joined(separator: " ")
        if ["stop", "wait", "quiet", "hold on"].contains(command) { return true }
        guard words.count >= 3 else { return false }
        if firstCandidate == nil { firstCandidate = now }
        return final || now.timeIntervalSince(firstCandidate!) >= 0.15
    }
}


// Local timing only: no model call, and ASR punctuation cannot shorten the pause.
// Very short fragments are commonly the beginning of a thought, so they get a
// wider window while substantive utterances retain the low-latency handoff.
func voicePause(_ text: String) -> TimeInterval {
    let words = text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    let unfinished: Set<String> = ["and", "but", "because", "so", "if", "when", "to", "with", "about", "the", "a", "an", "of", "for", "that", "is", "are", "was", "would", "could", "should", "my", "your", "like", "also"]
    let phrase = words.suffix(2).joined(separator: " ")
    let complete = words.joined(separator: " ")
    if ["yes", "yeah", "yep", "no", "okay", "ok", "correct", "next", "hello", "thanks", "thank you", "sounds good", "stop", "wait"].contains(complete) { return 1.0 }
    if keepListeningCommand(text) || unfinished.contains(words.last ?? "") || ["i think", "i mean", "i want", "let me", "how quickly", "how long"].contains(phrase) { return 3.0 }
    if words.count <= 3 { return 2.4 }
    if words.count <= 7 { return 2.0 }
    if words.count > 20 { return 1.65 }
    return 1.4
}

func keepListeningCommand(_ text: String) -> Bool {
    let words = text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    let phrase = words.joined(separator: " ")
    return ["not done", "i m not done", "im not done", "keep listening", "still talking"].contains(phrase)
}

// Apple's on-device recognizer can reset its partial text inside the same
// request, with every segment timestamp still zero. Preserve the completed
// prefix when that happens; ordinary revisions still replace the live suffix.
struct DictationDraft {
    private var prefix = ""
    private var retained: [String] = []
    private var current = ""
    var text: String { [prefix, retained.joined(separator: " "), current].filter { !$0.isEmpty }.joined(separator: " ") }

    private func normalized(_ words: [String]) -> [String] {
        words.map { $0.lowercased().filter { $0.isLetter || $0.isNumber } }
    }

    mutating func restart(preserving: Bool) {
        prefix = preserving ? text : ""
        retained = []; current = ""
    }

    mutating func update(_ incoming: String) {
        let old = current.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let next = incoming.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !next.isEmpty else { return }
        let oldWords = normalized(old), nextWords = normalized(next)
        // A later full hypothesis can restore the prefix itself.
        if !retained.isEmpty, next.count >= retained.count + old.count - 2,
           Array(nextWords.prefix(retained.count)) == normalized(retained) {
            retained = []
        } else if old.count >= 6 && next.count * 2 < old.count {
            var overlap = 0
            for count in 1...min(old.count, next.count) {
                if Array(oldWords.suffix(count)) == Array(nextWords.prefix(count)) { overlap = count }
            }
            retained += old.dropLast(overlap)
        }
        current = incoming
    }
}
