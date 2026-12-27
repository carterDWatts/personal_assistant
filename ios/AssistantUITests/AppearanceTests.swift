import XCTest
import UIKit

final class AppearanceTests: XCTestCase {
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
        XCTAssertTrue(app.buttons["Start morning"].waitForExistence(timeout: 5))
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
