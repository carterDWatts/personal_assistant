import XCTest
import AppIntents
@testable import Assistant

@MainActor final class QuickVoiceTests: XCTestCase {
    @available(iOS 18, *)
    func testShortcutRequiresExplicitSetup() async {
        let owner = UserDefaults.standard.string(forKey: QuickVoice.enabledKey)
        defer { UserDefaults.standard.set(owner, forKey: QuickVoice.enabledKey) }
        UserDefaults.standard.removeObject(forKey: QuickVoice.enabledKey)
        do {
            _ = try await TalkToBunnyMan().perform()
            XCTFail("Recording must be opt-in")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Lock Screen voice"))
        }
        XCTAssertNil(QuickVoice.shared.activityID)
        XCTAssertNil(QuickVoice.shared.state)
    }

    func testNoFallbackToChatOnAnOlderHost() async {
        let quick = QuickQuestion(request: { action, _ in
            XCTAssertEqual(action, "bootstrap")
            return ["host": ["online": true], "cursor": 90, "capabilities": ["speech": true]]
        })
        do {
            _ = try await quick.ask("What time is it?", schedule: false)
            XCTFail("Unscoped voice was accepted")
        } catch { XCTAssertTrue(error.localizedDescription.contains("lock screen service")) }
    }

    func testQuestionFiltersUnrelatedAndReplayedAudioAndWaitsForSpeech() async throws {
        var calls: [String] = [], played: [String] = []
        let quick = QuickQuestion(request: { action, args in
            calls.append(action)
            switch action {
            case "bootstrap": return ["host": ["online": true], "cursor": 90, "capabilities": ["quick_voice": true, "speech": true]]
            case "submit":
                XCTAssertEqual(args["mode"] as? String, "quick")
                XCTAssertEqual(args["voice"] as? String, "michael")
                XCTAssertEqual(args["speech"] as? Bool, true)
                XCTAssertNil(args["notification"])
                return ["turn_id": "mine"]
            default:
                XCTAssertEqual(args["turn_id"] as? String, "mine")
                func event(_ cursor: Int, _ turn: String, _ type: String, _ text: String) -> [String: Any] {
                    ["cursor": cursor, "turn_id": turn, "payload": ["type": type, "text": text, "unlock": false,
                        "status": "completed", "url": "data:audio/wav;base64,YQ=="]]
                }
                if calls.count == 3 {
                    return ["events": [event(91, "other", "speech", "private"),
                                       event(92, "mine", "quick_result", "Hello."),
                                       event(93, "mine", "end", "")], "has_more": true]
                }
                XCTAssertEqual(args["after"] as? Int64, 93)
                return ["events": [event(90, "mine", "speech", "stale"), event(94, "mine", "speech", "Hello."),
                                   event(94, "mine", "speech", "dup"), event(95, "mine", "speech_end", "")]]
            }
        })
        let answer = try await quick.ask("Hello", schedule: false, voice: "michael") { _, text in played.append(text) }
        XCTAssertEqual(calls, ["bootstrap", "submit", "events", "events"])
        XCTAssertEqual(played, ["Hello."])
        XCTAssertFalse(answer.unlock)
    }

    func testReviewNeverResubmitsAnAction() async throws {
        var calls: [String] = []
        let quick = QuickQuestion(request: { action, args in
            calls.append(action)
            switch action {
            case "bootstrap": return ["host": ["online": true], "cursor": "10", "capabilities": ["quick_voice": true]]
            case "submit":
                XCTAssertEqual(args["mode"] as? String, "quick_schedule")
                XCTAssertEqual(args["speech"] as? Bool, false)
                return ["turn_id": "mine"]
            default:
                return ["events": [
                    ["cursor": "11", "turn_id": "mine", "payload": ["type": "quick_result", "text": "Unlock", "unlock": true]],
                    ["cursor": "12", "turn_id": "mine", "payload": ["type": "end", "status": "completed"]]
                ]]
            }
        })
        let reply = try await quick.ask("Cancel every meeting.", schedule: true)
        XCTAssertTrue(reply.unlock)
        XCTAssertEqual(calls, ["bootstrap", "submit", "events"])
    }

    func testOnlyAnExplicitBoundedTimerStartsOnThePhone() {
        XCTAssertEqual(QuickTimer.duration("Set a timer for five minutes."), 300)
        XCTAssertEqual(QuickTimer.duration("Start a 10-minute timer"), 600)
        XCTAssertEqual(QuickTimer.duration("start timer for 1 hour"), 3600)
        for invalid in ["cancel my timer", "start 5 minutes", "set a timer for 2 seconds",
                        "set a timer for 12 hours", "Set a timer for 5 minutes and send an email",
                        "don't start a 5-minute timer", "set a timer for five or ten minutes"] {
            XCTAssertNil(QuickTimer.duration(invalid), invalid)
        }
    }
}
