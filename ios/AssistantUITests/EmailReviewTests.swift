import XCTest

final class EmailReviewTests: XCTestCase {
    func testQuietMorningContinuesWithoutAnotherMessage() {
        let app = XCUIApplication()
        app.launchArguments = ["--sample", "--morning-pause", "-draft", ""]
        app.launchEnvironment["SAMPLE_REPLY"] = "Ready when you are."
        app.launch()
        app.composerInput.tap()
        app.composerInput.typeText("Start my morning routine")
        app.buttons["Send message"].tap()
        let first = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Morning. Nothing")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 6))
        let next = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "That fits.")).firstMatch
        XCTAssertTrue(next.waitForExistence(timeout: 32))
    }

    func testMoneyCanAddAnotherBankWithoutAskingInChat() {
        let app = XCUIApplication(); app.launchArguments = ["--sample"]; app.launch()
        XCTAssertTrue(app.buttons["More options"].waitForExistence(timeout: 15))
        app.buttons["More options"].tap(); app.buttons["Money"].tap()
        let addBank = app.buttons["Add bank"]
        XCTAssertTrue(addBank.waitForExistence(timeout: 5))
        for index in 1...2 {
            addBank.tap()
            XCTAssertTrue(app.staticTexts["Connected sample bank \(index)"].waitForExistence(timeout: 5))
            XCTAssertTrue(addBank.isEnabled)
        }
        XCTAssertTrue(app.staticTexts["Sample checking"].exists)
        app.buttons["Close money"].tap()
        XCTAssertTrue(app.composerInput.waitForExistence(timeout: 5))
    }

    func testMoneyShowsBalancesAndStalenessWithoutOpeningChat() {
        let app = XCUIApplication(); app.launchArguments = ["--sample"]; app.launch()
        XCTAssertTrue(app.buttons["More options"].waitForExistence(timeout: 15))
        app.buttons["More options"].tap(); app.buttons["Money"].tap()
        XCTAssertTrue(app.staticTexts["Sample checking"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["I couldn’t refresh this connection. These figures may be out of date."].exists)
        let image = XCTAttachment(screenshot: app.screenshot()); image.name = "Money summary"; image.lifetime = .keepAlways; add(image)
        app.buttons["Close money"].tap()
        XCTAssertTrue(app.buttons["More options"].exists)
    }

    func testVisualFocusDisplayChangesPhaseWithoutCountdown() {
        let app = XCUIApplication(); app.launchArguments = ["--sample"]; app.launch()
        addUIInterruptionMonitor(withDescription: "Notifications") { alert in
            if alert.buttons["Allow"].exists { alert.buttons["Allow"].tap(); return true }
            return false
        }
        XCTAssertTrue(app.buttons["More options"].waitForExistence(timeout: 15))
        app.buttons["More options"].tap(); app.buttons["Focus timer"].tap()
        app.buttons["Reset focus timer"].tap()
        app.swipeUp()
        let length = app.steppers["Focus length"]
        for _ in 0..<180 {
            if length.label == "Focus · 1 min" { break }
            length.buttons["Focus length-Decrement"].tap()
        }
        XCTAssertEqual(length.label, "Focus · 1 min")
        app.buttons["Open focus display"].tap()
        XCTAssertTrue(app.buttons["Start focus"].waitForExistence(timeout: 5))
        app.buttons["Start focus"].tap(); app.tap()
        XCTAssertTrue(app.buttons["Pause"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Focus countdown"].exists)
        let focus = XCTAttachment(screenshot: app.screenshot()); focus.name = "Focus blocks"; focus.lifetime = .keepAlways; add(focus)
        app.buttons["Pause"].tap()
        XCTAssertTrue(app.staticTexts["Take your time."].waitForExistence(timeout: 5))
        app.buttons["Resume"].tap()
        XCTAssertTrue(app.staticTexts["Time for a break."].waitForExistence(timeout: 75))
        // Let the color transition settle, and verify it stays until acknowledged.
        Thread.sleep(forTimeInterval: 2)
        XCTAssertTrue(app.buttons["Start break"].isHittable)
        let end = XCTAttachment(screenshot: app.screenshot()); end.name = "Time to switch"; end.lifetime = .keepAlways; add(end)
        app.buttons["Start break"].tap()
        XCTAssertTrue(app.staticTexts["A little breathing room."].waitForExistence(timeout: 5))
        let rest = XCTAttachment(screenshot: app.screenshot()); rest.name = "Break blocks"; rest.lifetime = .keepAlways; add(rest)
        app.buttons["Close focus display"].tap()
        XCTAssertTrue(app.buttons["Reset focus timer"].waitForExistence(timeout: 5))
        app.buttons["Reset focus timer"].tap()
    }

    func testLeavingVoiceKeepsReplyRunning() {
        let app = XCUIApplication(); app.launchArguments = ["--sample", "--slow-reply-check", "-draft", ""]; app.launch()
        let talk = app.buttons["Talk instead of typing"]
        XCTAssertTrue(talk.waitForExistence(timeout: 15))
        talk.tap()
        app.buttons["Type instead"].tap()
        let input = app.composerInput
        input.tap(); input.typeText("Please draft an email.")
        app.buttons["Send message"].tap()
        app.buttons["End the voice conversation"].tap()
        XCTAssertTrue(talk.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["I’ve prepared the email for your review."].waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["Stop reply"].waitForNonExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Talk instead of typing"].exists)
    }

    func testStopReplyStillCancelsGeneration() {
        let app = XCUIApplication(); app.launchArguments = ["--sample", "--slow-reply-check", "-draft", ""]; app.launch()
        let input = app.composerInput
        XCTAssertTrue(input.waitForExistence(timeout: 15))
        input.tap(); input.typeText("Please draft an email.")
        app.buttons["Send message"].tap()
        app.buttons["Stop reply"].tap()
        XCTAssertTrue(app.buttons["Stop reply"].waitForNonExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Talk instead of typing"].exists)
        XCTAssertFalse(app.staticTexts["I’ve prepared the email for your review."].exists)
    }

    func testConversationIsVisibleOnOfflineRelaunch() {
        let app = XCUIApplication()
        app.launchArguments = ["--sample", "--cache-check"]
        app.launch()
        let reply = app.staticTexts["Morning. Nothing is on the calendar until the afternoon, so the dentist call is the one thing worth doing before lunch."]
        XCTAssertTrue(reply.waitForExistence(timeout: 15))
        // Backgrounding flushes the display cache before termination.
        XCUIDevice.shared.press(.home)
        app.terminate()
        app.launchArguments.append("--offline-check")
        app.launch()
        XCTAssertTrue(reply.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["What should I get done before lunch?"].exists)
        XCTAssertTrue(app.composerInput.exists)
    }

    func testReplyNotificationReturnsToChatInsteadOfInbox() {
        let app = XCUIApplication(); app.launchArguments = ["--sample", "--chat-reply-check"]; app.launch()
        addUIInterruptionMonitor(withDescription: "Notifications") { alert in
            if alert.buttons["Allow"].exists { alert.buttons["Allow"].tap(); return true }
            return false
        }
        XCTAssertTrue(app.buttons["Open inbox"].waitForExistence(timeout: 15))
        app.buttons["Open inbox"].tap(); app.tap()
        XCTAssertTrue(app.staticTexts["A few things I wanted to share."].waitForExistence(timeout: 5))
        XCUIDevice.shared.press(.home)
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").staticTexts["Your test reply is ready."]
        XCTAssertTrue(alert.waitForExistence(timeout: 30))
        alert.tap()
        XCTAssertTrue(app.buttons["More options"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.composerInput.exists)
        XCTAssertFalse(app.staticTexts["A few things I wanted to share."].exists)
        XCTAssertTrue(app.staticTexts["What should I get done before lunch?"].exists)
    }

    func testFocusTimerAlertsWhileAppIsBackgrounded() {
        let app = XCUIApplication(); app.launchArguments = ["--sample"]; app.launch()
        addUIInterruptionMonitor(withDescription: "Notifications") { alert in
            if alert.buttons["Allow"].exists { alert.buttons["Allow"].tap(); return true }
            return false
        }
        XCTAssertTrue(app.buttons["More options"].waitForExistence(timeout: 15))
        app.buttons["More options"].tap(); app.buttons["Focus timer"].tap()
        app.buttons["Reset focus timer"].tap()
        let length = app.steppers["Focus length"]
        for _ in 0..<180 {
            if length.label == "Focus · 1 min" { break }
            length.buttons["Focus length-Decrement"].tap()
        }
        XCTAssertEqual(length.label, "Focus · 1 min")
        app.buttons["Start focus"].tap(); app.tap()
        XCUIDevice.shared.press(.home)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let alert = springboard.staticTexts["Your focus timer is finished. Ready for a break?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 75))
        alert.tap()
        XCTAssertTrue(app.buttons["Start break"].waitForExistence(timeout: 10))
        app.buttons["Start break"].tap()
        XCTAssertTrue(app.buttons["Pause"].waitForExistence(timeout: 5))
        app.buttons["Reset focus timer"].tap()
    }

    func testFocusTimerCanPauseAndResumeAfterRelaunch() {
        let app = XCUIApplication(); app.launchArguments = ["--sample"]; app.launch()
        addUIInterruptionMonitor(withDescription: "Notifications") { alert in
            if alert.buttons["Allow"].exists { alert.buttons["Allow"].tap(); return true }
            return false
        }
        XCTAssertTrue(app.buttons["More options"].waitForExistence(timeout: 15))
        app.buttons["More options"].tap(); app.buttons["Focus timer"].tap()
        XCTAssertTrue(app.buttons["Reset focus timer"].waitForExistence(timeout: 5))
        app.buttons["Reset focus timer"].tap()
        app.buttons["Start focus"].tap()
        app.tap()
        XCTAssertTrue(app.buttons["Pause"].waitForExistence(timeout: 5))
        app.buttons["Close focus timer"].tap()
        XCTAssertTrue(app.buttons["Open focus timer"].waitForExistence(timeout: 5))
        app.buttons["Open focus timer"].tap()
        XCTAssertTrue(app.buttons["Pause"].waitForExistence(timeout: 5))
        app.buttons["Pause"].tap()
        let remaining = app.staticTexts["Focus countdown"].label
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Focus timer"; screenshot.lifetime = .keepAlways; add(screenshot)
        app.terminate(); app.launch()
        XCTAssertTrue(app.buttons["Open focus timer"].waitForExistence(timeout: 10))
        app.buttons["Open focus timer"].tap()
        XCTAssertTrue(app.buttons["Resume"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["Focus countdown"].label, remaining)
        app.buttons["Resume"].tap()
        XCTAssertTrue(app.buttons["Pause"].waitForExistence(timeout: 5))
        app.buttons["Reset focus timer"].tap(); app.buttons["Close focus timer"].tap()
        XCTAssertFalse(app.buttons["Open focus timer"].exists)
    }

    func testUnavailableVoiceDoesNotSilentlySwitchToSystemSpeech() {
        let app = XCUIApplication(); app.launchArguments = ["--sample", "--speech-unavailable"]; app.launch()
        let talk = app.buttons["Talk instead of typing"]
        XCTAssertTrue(talk.waitForExistence(timeout: 15))
        talk.tap()
        XCTAssertTrue(app.staticTexts["My usual voice is temporarily unavailable. You can still type."].waitForExistence(timeout: 5))
        XCTAssertTrue(talk.exists)
        XCTAssertTrue(app.composerInput.exists)
    }

    func testRecordingCanChoosePhotosWithoutLeavingChat() {
        let app = XCUIApplication(); app.launchArguments = ["--sample"]; app.launch()
        XCTAssertTrue(app.buttons["More options"].waitForExistence(timeout: 15))
        app.buttons["More options"].tap()
        app.buttons["Record or import conversation"].tap()
        XCTAssertTrue(app.buttons["Import recording"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.textFields["Recording name (optional)"].exists)
        app.buttons["Recording options"].tap()
        XCTAssertTrue(app.textFields["Recording name (optional)"].waitForExistence(timeout: 5))
        app.buttons["Recording options"].tap()
        let screen = XCTAttachment(screenshot: app.screenshot())
        screen.name = "Recording imports"; screen.lifetime = .keepAlways; add(screen)
        app.buttons["Import recording"].tap()
        XCTAssertTrue(app.buttons["Choose from Files"].exists)
        app.buttons["Choose from Photos"].tap()
        let cancel = app.buttons["Cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 10))
        cancel.tap()
        XCTAssertTrue(app.buttons["Import recording"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Pause"].exists)
        app.buttons["Done"].tap()
        XCTAssertTrue(app.composerInput.waitForExistence(timeout: 5))
    }

    func testSendingKeepsLatestReplyVisibleAfterKeyboardCollapses() {
        let app = XCUIApplication(); app.launchArguments = ["--sample", "--scroll-stress", "-draft", ""]; app.launch()
        let input = app.composerInput
        XCTAssertTrue(input.waitForExistence(timeout: 15))
        input.tap()
        input.typeText("First line.\nSecond line.\nThird line.\nFourth line.\nFifth line.\nSixth line.")
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        let reply = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH 'Latest reply ends here.'")).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["Talk instead of typing"].waitForExistence(timeout: 5))
        let visible = NSPredicate { _, _ in
            reply.exists && reply.frame.maxY > 200 && reply.frame.maxY < input.frame.minY
        }
        expectation(for: visible, evaluatedWith: app)
        waitForExpectations(timeout: 5)
        XCTAssertFalse(app.buttons["Scroll to latest"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Chat after send"; screenshot.lifetime = .keepAlways; add(screenshot)

        app.scrollViews["Conversation"].swipeDown()
        let latest = app.buttons["Scroll to latest"]
        XCTAssertTrue(latest.waitForExistence(timeout: 5))
        latest.tap()
        expectation(for: visible, evaluatedWith: app)
        waitForExpectations(timeout: 5)
        XCTAssertFalse(latest.exists)
    }

    func testLongDraftRemainsEditableAndScrolls() {
        let app = XCUIApplication(); app.launchArguments = ["--sample", "-draft", ""]; app.launch()
        let input = app.composerInput
        XCTAssertTrue(input.waitForExistence(timeout: 15))
        input.tap()
        let draft = (1...20).map { "Line \($0) of this longer message." }.joined(separator: "\n")
        input.typeText(draft)
        XCTAssertEqual(input.value as? String, draft)
        XCTAssertLessThan(input.frame.height, 200)
        input.swipeDown(); input.swipeUp()
        XCTAssertEqual(input.value as? String, draft)
        XCTAssertTrue(app.buttons["Send message"].isEnabled)
    }

    func testInboxAddsOnlySelectedMessageToChat() {
        let app = XCUIApplication(); app.launchArguments = ["--sample"]; app.launch()
        XCTAssertTrue(app.buttons["Open inbox"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.staticTexts["Your report is ready."].exists)
        app.buttons["Open inbox"].tap()
        XCTAssertTrue(app.staticTexts["Your report is ready."].waitForExistence(timeout: 5))
        app.staticTexts["Your report is ready."].tap()
        XCTAssertTrue(app.buttons["Open inbox"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Your report is ready."].exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Replying to'")).firstMatch.exists)
        app.buttons["Cancel notification reply"].tap()
        XCTAssertTrue(app.staticTexts["Your report is ready."].waitForNonExistence(timeout: 5))
        app.buttons["Open inbox"].tap()
        XCTAssertTrue(app.staticTexts["Your report is ready."].waitForExistence(timeout: 5))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Inbox"; screenshot.lifetime = .keepAlways; add(screenshot)
    }
    func testFailedConnectionShowsRetryAndCanBeDismissed() {
        let app = XCUIApplication(); app.launchArguments = ["--sample", "--connection", "--connection-failure"]; app.launch()
        let connect = app.buttons["Connect Google"]
        XCTAssertTrue(connect.waitForExistence(timeout: 15)); connect.tap()
        XCTAssertTrue(app.staticTexts["Google sign-in failed."].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Try again"].exists)
        app.buttons["Try again"].tap()
        XCTAssertTrue(app.staticTexts["Google sign-in failed."].waitForExistence(timeout: 5))
        app.buttons["Dismiss connection"].tap()
        XCTAssertTrue(app.buttons["Try again"].waitForNonExistence(timeout: 5))
    }
    func testUnconfiguredNotionExplainsWhyNoBrowserOpened() {
        let app = XCUIApplication(); app.launchArguments = ["--sample", "--connection", "--connection-unconfigured"]; app.launch()
        let connect = app.buttons["Connect Notion"]
        XCTAssertTrue(connect.waitForExistence(timeout: 15)); connect.tap()
        XCTAssertTrue(app.staticTexts["I can’t open Notion sign-in yet. The app’s developer registration still needs to be completed."].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Try again"].exists)
        XCTAssertTrue(app.buttons["Dismiss connection"].exists)
        XCTAssertFalse(app.secureTextFields.firstMatch.exists)
    }
    func testSuccessfulConnectionClosesTheCard() {
        let app = XCUIApplication(); app.launchArguments = ["--sample", "--connection"]; app.launch()
        let connect = app.buttons["Connect Google"]
        XCTAssertTrue(connect.waitForExistence(timeout: 15)); connect.tap()
        XCTAssertTrue(app.buttons["Dismiss connection"].waitForNonExistence(timeout: 5))
    }
    func testSundayOpensApprovalWithoutAskingForAKey() {
        let app = XCUIApplication()
        app.launchArguments = ["--sample"]
        app.launch()
        let more = app.buttons["More options"]
        XCTAssertTrue(more.waitForExistence(timeout: 15))
        more.tap()
        app.buttons["Settings"].tap()
        app.buttons["Connections"].tap()
        let sunday = app.staticTexts["Sunday"]
        XCTAssertTrue(sunday.waitForExistence(timeout: 5))
        if !sunday.isHittable { app.swipeUp() }
        let row = app.cells.containing(.staticText, identifier: "Sunday").firstMatch
        XCTAssertTrue(row.buttons["Connect"].waitForExistence(timeout: 5))
        row.buttons["Connect"].tap()
        XCTAssertTrue(row.buttons["Disconnect"].waitForExistence(timeout: 6))
        XCTAssertFalse(app.secureTextFields.firstMatch.exists)
        row.buttons["Disconnect"].tap()
        XCTAssertTrue(row.buttons["Connect"].waitForExistence(timeout: 5))
    }
    func testDraftShowsRecipientsAndRequiresSendButton() {
        let app = XCUIApplication()
        app.launchArguments = ["--sample"]
        app.launch()
        XCTAssertTrue(app.buttons["Attach photos"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["Email drafts"].exists)
        let input = app.composerInput
        input.tap(); input.typeText("Write an email")
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        let card = app.buttons["email-draft-sample-draft"]
        XCTAssertTrue(card.waitForExistence(timeout: 10)); card.tap()
        XCTAssertTrue(app.staticTexts["me@example.com"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["alex@example.com"].exists)
        XCTAssertFalse(app.staticTexts["Sent through Gmail."].exists)
        XCTAssertTrue(app.buttons["Send email"].isEnabled)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Draft review"; screenshot.lifetime = .keepAlways
        add(screenshot)
        app.buttons["Send email"].tap()
        XCTAssertTrue(app.staticTexts["Sent through Gmail."].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Send email"].exists)
    }
}
