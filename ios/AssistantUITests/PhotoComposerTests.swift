import XCTest

extension XCUIApplication {
    var composerInput: XCUIElement { descendants(matching: .any)["chat-composer-input"].firstMatch }
}

final class PhotoComposerTests: XCTestCase {
    func testPhotoStaysWithItsCaptionFromDraftToChat() throws {
        let app = XCUIApplication()
        let caption = "What do you notice in this photo?"
        app.launchArguments = ["--sample", "-draft", caption]
        app.launch()
        func attachPhoto(at index: Int) throws {
            let attach = app.buttons["Attach photos"]
            XCTAssertTrue(attach.waitForExistence(timeout: 10))
            attach.tap()
            let photos = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH[c] 'Photo,' AND NOT label CONTAINS[c] ', Photo,'"))
            if !photos.firstMatch.waitForExistence(timeout: 4) {
                if app.staticTexts["No Photos or Videos"].exists { throw XCTSkip("The simulator photo library is empty.") }
                XCTFail("The photo picker did not present a selectable photo.")
                return
            }
            let photo = photos.element(boundBy: min(index, photos.count - 1))
            // iOS 26 exposes the thumbnail bounds but handles touches on the grid itself.
            if photo.isHittable { photo.tap() }
            else {
                let tile = photo.frame
                XCTAssertTrue(app.staticTexts["Loading…"].waitForNonExistence(timeout: 10))
                app.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: tile.midX, dy: tile.midY)).tap()
            }
            let confirm = app.buttons.matching(NSPredicate(format: "label IN %@", ["Add", "Done"])).firstMatch
            XCTAssertTrue(confirm.waitForExistence(timeout: 5))
            confirm.tap()
        }
        try attachPhoto(at: 0)
        let remove = app.buttons["Remove photo 1"]
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(remove.frame.width, 44)
        try attachPhoto(at: 3)
        let second = app.buttons["Remove photo 2"]
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        remove.tap()
        XCTAssertFalse(second.exists)
        XCTAssertTrue(remove.exists)
        XCTAssertEqual(app.composerInput.value as? String, caption)
        let composer = XCTAttachment(screenshot: app.screenshot())
        composer.name = "Attached photo"; composer.lifetime = .keepAlways; add(composer)
        app.buttons["Send message"].tap()
        let photo = app.buttons["Open photo"]
        XCTAssertTrue(photo.waitForExistence(timeout: 8))
        XCTAssertFalse(remove.exists)
        let bubble = app.staticTexts[caption]
        XCTAssertLessThanOrEqual(photo.frame.maxY, bubble.frame.minY)
        XCTAssertEqual(photo.frame.maxX, bubble.frame.maxX, accuracy: 16)
        let sent = XCTAttachment(screenshot: app.screenshot())
        sent.name = "Sent photo and caption"; sent.lifetime = .keepAlways; add(sent)
        photo.tap()
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 5))
        app.buttons["Done"].tap()
    }

    func testComposerGrowsThroughEightLinesAndThenScrolls() {
        let app = XCUIApplication()
        app.launchArguments = ["--sample", "-draft", ""]
        app.launch()
        let input = app.composerInput
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap()
        input.typeText((1...6).map { "Line \($0)" }.joined(separator: "\n"))
        let six = input.frame.height
        input.typeText("\nLine 7\nLine 8")
        XCTAssertGreaterThan(input.frame.height, six + 20)
        input.typeText("\nLine 9")
        let nine = input.frame.height
        input.typeText("\nLine 10\nLine 11\nLine 12\nLine 13\nLine 14")
        XCTAssertEqual(input.frame.height, nine, accuracy: 2)
        XCTAssertTrue((input.value as? String)?.hasSuffix("Line 14") == true)
        XCTAssertTrue(app.buttons["Send message"].isHittable)
    }
}
