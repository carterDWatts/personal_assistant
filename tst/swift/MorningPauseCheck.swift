import Foundation

@main struct MorningPauseCheck {
    @MainActor static func main() async throws {
        let pause = MorningPause()
        var state = MorningPause.State.waiting
        var count = 0
        pause.arm(delay: .milliseconds(300), state: { state }, advance: { count += 1 })
        try await Task.sleep(for: .milliseconds(600))
        precondition(count == 0)
        state = .quiet
        try await Task.sleep(for: .seconds(1))
        precondition(count == 1)
        pause.arm(delay: .zero, state: { .quiet }, advance: { count += 1 })
        pause.cancel()
        pause.arm(delay: .zero, state: { .left }, advance: { count += 1 })
        await Task.yield()
        precondition(count == 1)
    }
}
