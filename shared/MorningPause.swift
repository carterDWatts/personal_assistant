import Foundation

/// Count only uninterrupted quiet after playback. A follow-up belongs to one live reply.
@MainActor final class MorningPause {
    enum State { case quiet, waiting, left }
    private var timer: Task<Void, Never>?

    func cancel() {
        timer?.cancel()
        timer = nil
    }

    func arm(delay: Duration, state: @escaping () -> State, advance: @escaping () -> Void) {
        cancel()
        timer = Task {
            let clock = ContinuousClock()
            let expires = clock.now + .seconds(180)
            var since: ContinuousClock.Instant?
            while !Task.isCancelled && clock.now < expires {
                switch state() {
                case .left: return
                case .waiting: since = nil
                case .quiet:
                    let start = since ?? clock.now
                    since = start
                    if clock.now - start >= delay { advance(); return }
                }
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
    }
}
