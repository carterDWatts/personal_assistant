import XCTest
import UIKit

final class AppearanceTests: XCTestCase {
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
