import XCTest
@testable import Assistant

@MainActor final class MessageTests: XCTestCase {
    func testIgnoredVoiceOnlyRemovesItsOwnTemporaryBubble() {
        var state = ReplyState()
        let earlier = ChatMessage(role: "user", text: "Wait")
        let pickup = ChatMessage(role: "user", text: "Wait")
        var rows = [earlier, pickup]
        state.voiceInput = ("live", pickup.id)
        state.begin("live", messages: &rows)
        state.ignoreVoice("old", messages: &rows)
        XCTAssertEqual(rows.count, 3)
        state.ignoreVoice("live", messages: &rows)
        state.end("live", messages: &rows)
        XCTAssertEqual(rows.map(\.id), [earlier.id])
        state.begin("next", messages: &rows)
        state.ignoreVoice("live", messages: &rows)
        XCTAssertTrue(state.update("Yes?", turn: "next", replace: false, messages: &rows))
        XCTAssertEqual(rows.map(\.text), ["Wait", "Yes?"])
    }

    func testTableInStreamAndHistoryPreservesInlineFormattingAndMissingCells() throws {
        let prefix = "Options\n\nItem | Cost | Notes\n:--- | ---: | :---:\n"
        let body = "**Train** | $20 | [Map](https://example.org)\nA\\|B | | Late\n"
        var reply = ReplyState()
        var messages: [ChatMessage] = []
        reply.begin("trip", messages: &messages)
        for part in [prefix, body, "\nTake the train."] {
            XCTAssertTrue(reply.update(part, turn: "trip", replace: false, messages: &messages))
        }
        let live = try XCTUnwrap(messages.first)
        let stored = try XCTUnwrap(ChatMessage.stored(["role": "assistant", "content": live.text]))
        for message in [live, stored] {
            let blocks = ReplyBlock.parse(message.text)
            guard blocks.count == 3, case .prose("Options") = blocks[0],
                  case .table(let table) = blocks[1], case .prose("Take the train.") = blocks[2]
            else { return XCTFail("Expected a table between both paragraphs") }
            XCTAssertEqual(table.rows.map { $0.map { String($0.characters) } }, [
                ["Item", "Cost", "Notes"], ["Train", "$20", "Map"], ["A|B", "", "Late"]
            ])
            XCTAssertEqual(table.columns.map(\.alignment), [.left, .right, .center])
            XCTAssertEqual(table.rows[1][0].inlinePresentationIntent, .stronglyEmphasized)
            XCTAssertEqual(table.rows[1][2].link?.absoluteString, "https://example.org")
        }
    }

    func testPartialTablesAndCodeSamplesStayInProse() {
        for text in ["Name | Cost\n--- | ", "Run cat input | sort -u", "```md\n| A | B |\n|---|---|\n| x | y |\n```"] {
            let blocks = ReplyBlock.parse(text)
            guard blocks.count == 1, case .prose(let original) = blocks.first else { return XCTFail(text) }
            XCTAssertEqual(original, text)
        }
    }

    func testServiceFailuresPreserveLogin() {
        for status in [402, 429, 500, 502, 503] {
            let error = AccountError(status: status, body: ["message": "Service unavailable"])
            XCTAssertFalse(error.invalidatesSession)
            XCTAssertFalse(error.localizedDescription.contains("Sign in again"))
        }
        XCTAssertTrue(AccountError(status: 402, body: [:]).localizedDescription.contains("service limit"))
        XCTAssertFalse(AccountError(status: 401, body: ["message": "Invalid API key"]).invalidatesSession)
        XCTAssertFalse(AccountError("The sign-in reply was incomplete.").invalidatesSession)
        for code in ["refresh_token_not_found", "refresh_token_already_used", "session_expired", "session_not_found", "user_not_found", "user_banned"] {
            XCTAssertTrue(AccountError(status: 400, body: ["error_code": code]).invalidatesSession)
        }
        XCTAssertTrue(AccountError(status: 400, body: ["error": "invalid_grant"]).invalidatesSession)
        XCTAssertEqual(AccountError(status: 400, body: ["message": "Try a new link"]).localizedDescription, "Try a new link")
    }

    func testFocusDisplayRestoresScreenSleepPolicy() {
        let original = UIApplication.shared.isIdleTimerDisabled
        defer { UIApplication.shared.isIdleTimerDisabled = original }
        let lock = FocusDisplayWakeLock()
        for prior in [false, true] {
            UIApplication.shared.isIdleTimerDisabled = prior
            lock.setEnabled(true); lock.setEnabled(true)
            XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)
            lock.setEnabled(false); lock.setEnabled(false)
            XCTAssertEqual(UIApplication.shared.isIdleTimerDisabled, prior)
        }
    }

    func testFocusSoundDefaultsToSilentAndPersistsChoice() {
        let name = "FocusTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let timer = Pomodoro(defaults: defaults)
        XCTAssertFalse(timer.soundEnabled)
        timer.setSound(true)
        XCTAssertTrue(Pomodoro(defaults: defaults).soundEnabled)
        timer.setSound(false)
        XCTAssertFalse(Pomodoro(defaults: defaults).soundEnabled)
    }

    func testProactiveMessageDoesNotTakeOverReplyAndCarriesExactReference() async throws {
        let transport = MessageTransport()
        let chat = Chat(transport: transport)
        chat.clearNotificationDiscussion()
        defer { chat.clearNotificationDiscussion(); transport.close() }
        transport.emit(["type":"ready"])
        transport.emit(["type":"start", "turn_id":"turn"])
        transport.emit(["type":"delta", "turn_id":"turn", "text":"Here is your reply."])
        transport.emit(["type":"proactive", "message":transport.row])
        transport.emit(["type":"proactive", "message":transport.row])
        transport.emit(["type":"end", "turn_id":"turn"])
        transport.emit(["type":"ready"])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(chat.messages.filter { $0.databaseID == "123" }.count, 0)
        XCTAssertTrue(chat.messages.contains { $0.text == "Here is your reply." })
        XCTAssertFalse(chat.messages.contains { $0.pending })
        XCTAssertFalse(chat.liveVoice.speaking)
        chat.discussNotification(kind: "notice", id: "notice", title: "I found something useful.", messageID: "123")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(chat.messages.filter { $0.databaseID == "123" }.count, 1)
        chat.draft = "Yes, show me."
        chat.send()
        XCTAssertEqual(transport.reference?["message_id"], "123")
        XCTAssertEqual(transport.reference?["id"], "notice")
        XCTAssertNil(chat.notificationDiscussion)
    }

    func testNotificationOutsideHistoryFetchesAndFocusesItsMessage() async throws {
        let transport = MessageTransport()
        let chat = Chat(transport: transport)
        chat.clearNotificationDiscussion()
        defer { chat.clearNotificationDiscussion(); transport.close() }
        transport.emit(["type":"ready"])
        try await Task.sleep(for: .milliseconds(50))
        chat.discussNotification(kind: "notice", id: "notice", title: "Older message", messageID: "123")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(chat.messages.last?.databaseID, "123")
        XCTAssertEqual(chat.focusedMessage, chat.messages.last?.id)
        XCTAssertEqual(transport.request?["message_id"] as? String, "123")
    }
}

@MainActor private final class MessageTransport: Transport {
    let events: AsyncStream<[String: Any]>
    let emit: ([String: Any]) -> Void
    private let finish: () -> Void
    var reference: [String:String]?
    var request: [String:Any]?
    let row: [String:Any] = ["id":123,"role":"assistant","content":"I found something useful.","payload":["reference":["kind":"notice","id":"notice"]]]
    init() {
        let pair = AsyncStream<[String:Any]>.makeStream()
        events = pair.stream
        emit = { pair.continuation.yield($0) }
        finish = { pair.continuation.finish() }
    }
    func connect(clear: Bool) {}
    func send(_ text: String, id: UUID, speech: Bool, model: String?, mode: String, notification: [String:String]?) { reference = notification }
    func stop() {}
    func foreground(_ active: Bool) {}
    func close() { finish() }
    func clientRequest(_ action: String, _ args: [String:Any]) async throws -> [String:Any] {
        XCTAssertEqual(action, "inbox_open")
        return ["message":row]
    }
    func reminderRequest(_ action: String, _ args: [String:Any]) async throws -> [String:Any] {
        if action == "notification_message" { request=args }
        return ["message":row]
    }
    func importPart(_ args: [String:Any]) async throws {}
    func imports() async throws -> [[String:Any]] { [] }
    func connections() async throws -> [[String:Any]] { [] }
    func startConnection(provider: String, grant: String?) async throws -> (intent:String,url:URL?) { ("",nil) }
    func connectionState(intent: String) async throws -> (state:String,error:String?) { ("",nil) }
    func connectToken(provider: String, token: String) async throws -> String { "" }
    func removeConnection(provider: String, grant: String?) async throws {}
}
