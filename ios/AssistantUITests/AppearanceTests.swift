import XCTest
import UIKit

final class AppearanceTests: XCTestCase {
    func testFailedCalendarSyncDoesNotShowAFreeDay() {
        let app = XCUIApplication()
        app.launchArguments = ["--sample"]
        app.launchEnvironment["SAMPLE_DAY"] = #"{"calendar":{"error":"Calendar sync failed","calendars":[{"events":[]}]}}"#
        app.launch()
        app.buttons["Open calendar"].tap()
        XCTAssertTrue(app.staticTexts["Calendar sync failed"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["No events scheduled"].exists)
    }

    func testDaySheetShowsOneListAtATime() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--sample", "-draft", ""]
        let calendar = Calendar.current
        let tomorrow = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: Date())))
        let iso = ISO8601DateFormatter()
        var events = ["Design review", "Lunch with Sam", "Project check-in", "Pick up the prints"].enumerated().map { index, title in
            let start = tomorrow.addingTimeInterval(Double(10 + 2 * index) * 3600)
            return ["id": String(index), "summary": title, "start": ["dateTime": iso.string(from: start)],
                    "end": ["dateTime": iso.string(from: start.addingTimeInterval(1800))]] as [String: Any]
        }
        events.append(["id": "cancelled", "summary": "Cancelled meeting", "status": "cancelled",
                       "start": ["dateTime": iso.string(from: tomorrow.addingTimeInterval(-3600))],
                       "end": ["dateTime": iso.string(from: tomorrow)]])
        let sample: [String: Any] = [
            "calendar": ["calendars": [["calendar": "Personal", "events": events]], "fetched_at": iso.string(from: Date())],
            "reminders": [["id": "1", "title": "Return the keys", "context": "Front desk"]],
            "plans": [["id": "1", "section": "current", "item": "Finish the book"],
                      ["id": "2", "section": "review", "item": "Check the itinerary"]]
        ]
        app.launchEnvironment["SAMPLE_DAY"] = String(decoding: try JSONSerialization.data(withJSONObject: sample), as: UTF8.self)
        app.launch()
        app.buttons["Open calendar"].tap()
        let next = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Design review'")).firstMatch
        XCTAssertTrue(next.waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["No events scheduled"].exists)
        XCTAssertFalse(app.staticTexts["Earlier today"].exists)
        XCTAssertFalse(app.staticTexts["Finish the book"].exists)
        XCTAssertFalse(app.buttons["Start morning"].exists)
        snapshot(app, "Free day")
        next.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Lunch with Sam'")).firstMatch.waitForExistence(timeout: 4))
        snapshot(app, "Busy day")
        app.segmentedControls.buttons["Reminders"].tap()
        app.buttons["Return the keys"].tap()
        XCTAssertTrue(app.staticTexts["Front desk"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["In an hour"].exists)
        snapshot(app, "Reminders")
        app.segmentedControls.buttons["Plans"].tap()
        XCTAssertTrue(app.staticTexts["Finish the book"].exists)
        XCTAssertFalse(app.staticTexts["Check the itinerary"].exists)
        app.buttons["Day filter"].tap()
        app.buttons["Needs review"].tap()
        XCTAssertTrue(app.staticTexts["Check the itinerary"].waitForExistence(timeout: 4))
        snapshot(app, "Plans")
        app.buttons["Day options"].tap()
        app.buttons["Sync and notifications"].tap()
        XCTAssertTrue(app.staticTexts["Memory up to date"].waitForExistence(timeout: 4))
        app.buttons["Done"].tap()
        app.segmentedControls.buttons["Schedule"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Lunch with Sam'")).firstMatch.exists)
        app.buttons[Date().formatted(date: .complete, time: .omitted)].tap()
        XCTAssertTrue(app.staticTexts["No events scheduled"].waitForExistence(timeout: 4))
    }

    private func snapshot(_ app: XCUIApplication, _ name: String) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    func testChatScrollsBehindFixedControls() {
        let app = XCUIApplication()
        app.launchArguments = ["--sample", "--scroll-stress"]
        app.launch()

        let conversation = app.scrollViews["Conversation"]
        let inbox = app.buttons["Open inbox"]
        let calendar = app.buttons["Open calendar"]
        let menu = app.buttons["More options"]
        XCTAssertTrue(conversation.waitForExistence(timeout: 10))
        let controls = [inbox, calendar, menu]
        let frames = controls.map(\.frame)
        for frame in frames {
            XCTAssertLessThanOrEqual(conversation.frame.minY, frame.minY)
            XCTAssertGreaterThanOrEqual(frame.width, 44)
            XCTAssertGreaterThanOrEqual(frame.height, 44)
        }

        conversation.swipeDown()
        XCTAssertTrue(app.buttons["Scroll to latest"].waitForExistence(timeout: 5))
        XCTAssertEqual(controls.map(\.frame), frames)
        for control in controls { XCTAssertTrue(control.isHittable) }
        calendar.tap()
        XCTAssertTrue(app.buttons["Day options"].waitForExistence(timeout: 5))
        app.buttons["Day options"].tap()
        XCTAssertTrue(app.buttons["Review day"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Start morning"].exists)
    }

    @available(iOS 18, *)
    func testLockScreenVoiceIsOptIn() {
        let app = XCUIApplication()
        app.launchArguments = ["--sample", "-quickVoiceOwner", ""]
        app.launch()
        app.buttons["More options"].tap()
        app.buttons["Settings"].tap()
        let row = app.buttons["Lock Screen voice"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        if !row.isHittable { app.swipeUp() }
        row.tap()
        let toggle = app.switches["Allow while locked"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "0")
        XCTAssertFalse(app.buttons["Try it now"].exists)
        XCTAssertFalse(app.switches["Include calendar titles and times"].exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Vocal Shortcuts'")).firstMatch.exists)
    }

    func testAccountActionsStayInSettings() {
        let app = XCUIApplication()
        app.launchArguments = ["--sample"]
        app.launch()
        app.buttons["More options"].tap()
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 5))
        for title in ["Connections", "Import context", "Sign out", "Start morning"] {
            XCTAssertFalse(app.buttons[title].exists, title)
        }
        XCTAssertTrue(app.buttons["Record or import conversation"].exists)
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.buttons["Connections"].waitForExistence(timeout: 5))
        app.buttons["Import context"].tap()
        XCTAssertTrue(app.staticTexts["Give me context"].waitForExistence(timeout: 5))
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    }

    func testCalendarTableFitsAcrossChatAndKeepsProseIndented() {
        let app = XCUIApplication()
        app.launchArguments = ["--sample"]
        app.launchEnvironment["SAMPLE_REPLY"] = """
        | Calendar | What goes there |
        | --- | --- |
        | **Main** | Work and admin |
        | **Recruiting** | Interviews and recruiter follow-ups |
        | **Fitness** | Gym, sauna and workouts |
        | **Projects & Hobbies** | App development and creative time |
        | **Personal** | Social plans, outings and downtime |

        Here is the breakdown.
        """
        app.launch()
        let left = app.staticTexts["Calendar"]
        let right = app.staticTexts["Interviews and recruiter follow-ups"]
        XCTAssertTrue(right.waitForExistence(timeout: 8))
        let prose = app.staticTexts["Here is the breakdown."]
        XCTAssertFalse(app.scrollViews["Reply table"].exists)
        XCTAssertLessThan(left.frame.minX, prose.frame.minX)
        XCTAssertGreaterThanOrEqual(left.frame.minX, app.frame.minX)
        XCTAssertLessThanOrEqual(right.frame.maxX, app.frame.maxX)
        XCTAssertGreaterThan(right.frame.height, left.frame.height)
        XCTAssertLessThan(right.frame.maxY, app.staticTexts["Fitness"].frame.minY)
        XCTAssertLessThan(app.staticTexts["Social plans, outings and downtime"].frame.maxY, prose.frame.minY)
        snapshot(app, "Calendar table")
    }

    func testReplyImageUsesBothGutters() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--sample"]
        app.launchEnvironment["SAMPLE_REPLY"] = "Here's the chart."
        let image = try XCTUnwrap(UIImage(systemName: "chart.bar.xaxis")?.pngData())
        app.launchEnvironment["SAMPLE_REPLY_PNG"] = image.base64EncodedString()
        app.launch()
        let photo = app.buttons["Open photo"]
        XCTAssertTrue(photo.waitForExistence(timeout: 8))
        let paragraph = app.staticTexts["Here's the chart."]
        XCTAssertLessThan(photo.frame.minX, paragraph.frame.minX)
        XCTAssertGreaterThan(photo.frame.width, app.frame.width * 0.88)
        XCTAssertLessThanOrEqual(photo.frame.maxX, app.frame.maxX)
    }

    func testWideReplyTableScrollsIndependentlyOfChat() {
        let app = XCUIApplication()
        app.launchArguments = ["--sample"]
        app.launchEnvironment["SAMPLE_REPLY"] = """
        Here are your options.

        | Route | Departure | Travel time | Arrival station | Fare |
        | --- | --- | ---: | --- | ---: |
        | Express | 9:20 AM | 35 min | Central Station, on the lower level next to the bus terminal | $12 |
        | Local | 9:05 AM | 55 min | Market Street | $8 |

        The express is faster.
        """
        app.launch()
        let route = app.staticTexts["Route"]
        XCTAssertTrue(route.waitForExistence(timeout: 8))
        let express = app.staticTexts["Express"]
        XCTAssertEqual(route.frame.minX, express.frame.minX, accuracy: 1)
        XCTAssertGreaterThan(express.frame.minY, route.frame.maxY)
        let paragraph = app.staticTexts["The express is faster."]
        let original = paragraph.frame
        let table = app.scrollViews["Reply table"]
        XCTAssertLessThan(table.frame.minX, original.minX)
        XCTAssertLessThanOrEqual(table.frame.maxX, app.frame.maxX)
        table.swipeLeft()
        XCTAssertTrue(app.staticTexts["$12"].isHittable)
        let station = app.staticTexts["Central Station, on the lower level next to the bus terminal"]
        XCTAssertGreaterThan(station.frame.height, express.frame.height)
        XCTAssertLessThan(station.frame.maxY, app.staticTexts["Market Street"].frame.minY)
        XCTAssertEqual(original.minX, paragraph.frame.minX, accuracy: 1)
    }

    func testDarkChatPersistsAndSystemRestoresDeviceAppearance() throws {
        let device = XCUIDevice.shared
        let original = device.appearance
        defer { device.appearance = original }
        device.appearance = .light
        let app = XCUIApplication()
        app.launchArguments = ["--sample"]
        app.launch()

        func openSettings() {
            app.buttons["More options"].tap()
            app.buttons["Settings"].tap()
            XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        }
        func select(_ appearance: String) {
            let choice = app.segmentedControls.buttons[appearance]
            choice.tap()
            XCTAssertTrue(choice.isSelected, appearance)
            let snapshot = XCTAttachment(screenshot: app.screenshot())
            snapshot.name = "Settings " + appearance
            add(snapshot)
        }
        // Sample the chat margin, clear of messages, toolbars, and the composer.
        func checkChat(dark: Bool) throws {
            XCTAssertTrue(app.buttons["More options"].waitForExistence(timeout: 5))
            let screen = app.screenshot()
            let snapshot = XCTAttachment(screenshot: screen)
            snapshot.name = dark ? "Chat dark" : "Chat light"
            add(snapshot)
            let image = try XCTUnwrap(screen.image.cgImage)
            let patch = try XCTUnwrap(image.cropping(to: CGRect(x: 5, y: image.height / 2, width: 1, height: 1)))
            let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                                                  bytesPerRow: 1, space: CGColorSpaceCreateDeviceGray(),
                                                  bitmapInfo: CGImageAlphaInfo.none.rawValue))
            context.draw(patch, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            let brightness = try XCTUnwrap(context.data).load(as: UInt8.self)
            XCTAssertEqual(brightness < 128, dark)
        }

        openSettings()
        select("Dark")
        app.buttons["Done"].tap()
        try checkChat(dark: true)
        app.terminate()
        app.launch()
        try checkChat(dark: true)
        openSettings()
        select("System")
        app.buttons["Done"].tap()
        try checkChat(dark: false)
        device.appearance = .dark
        try checkChat(dark: true)
        openSettings()
        select("Light")
        app.buttons["Done"].tap()
        try checkChat(dark: false)
        openSettings()
        select("System")
        app.buttons["Done"].tap()
        try checkChat(dark: true)
    }
}
