import SwiftUI
import WebKit
import XCTest
@testable import Assistant

@MainActor final class BrowserTests: XCTestCase {
    private let form = """
    <meta name="viewport" content="width=device-width, initial-scale=1"><style>
    body { font: 16px system-ui; margin: 24px; color-scheme: light dark }
    label,input { display:block; margin:12px 0 } button,a { margin-right:12px }
    </style><title>Account settings</title><p id="status">Original setting</p>
    <label>Delivery day <input id="day"></label>
    <button onclick="document.querySelector('#status').innerText='Saved '+day.value">Save settings</button>
    <a href="/help">Help</a>
    """
    private func fixture() -> WebsiteBrowser {
        WebsiteBrowser { [form] web, request in web.loadHTMLString(form, baseURL: request.url) }
    }
    private func wait(_ message: String, until ready: () -> Bool) async throws {
        for _ in 0..<240 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail(message)
        throw NSError(domain: "BrowserTest", code: 1)
    }
    private func run(_ browser: WebsiteBrowser, _ op: String, _ fields: [String: Any] = [:]) async -> [String: Any] {
        await browser.run(fields.merging(["operation":op,"session":"test"]) { _, new in new }) { true }
    }
    private func open(_ browser: WebsiteBrowser) async throws -> [String: Any] {
        let pending = Task { await run(browser,"open",["url":"https://shop.example.com/settings","task":"Change delivery day"]) }
        try await wait("Missing access review") { browser.review != nil }
        XCTAssertNil(browser.web)
        browser.decide(true, id: try XCTUnwrap(browser.review?.id))
        return await pending.value
    }

    func testReviewAndVerifyAForm() async throws {
        let browser = fixture()
        defer { browser.close() }
        let first = try await open(browser)
        let snap = try XCTUnwrap(first["snapshot"] as? String, String(describing: first))
        let rows = try XCTUnwrap(first["controls"] as? [[String: Any]])
        let field = try XCTUnwrap(rows.first { $0["kind"] as? String == "field" }?["control"])
        let save = try XCTUnwrap(rows.first { $0["label"] as? String == "Save settings" }?["control"])
        let args: [String: Any] = ["snapshot":snap,"steps":[["control":field,"value":"Friday"],["control":save]]]
        let denied = Task { await run(browser,"act",args) }
        try await wait("Missing form review") { browser.review != nil }
        XCTAssertTrue(browser.review!.details.contains("Delivery day → Friday"))
        browser.decide(false,id:browser.review!.id)
        let cancelled = await denied.value
        XCTAssertNotNil(cancelled["error"])
        let accepted = Task { await run(browser,"act",args) }
        try await wait("Missing second review") { browser.review != nil }
        browser.decide(true,id:browser.review!.id)
        let result = await accepted.value
        XCTAssertEqual(result["dispatched"] as? Bool,true)
        let after = await run(browser,"read")
        XCTAssertTrue((after["text"] as? String)?.contains("Saved Friday") == true)
        let replay = await run(browser,"act",args)
        XCTAssertNotNil(replay["error"])
    }

    func testChangedControlAndCancelledTurnCannotSubmit() async throws {
        let browser = fixture()
        defer { browser.close() }
        let first = try await open(browser)
        let snap = try XCTUnwrap(first["snapshot"] as? String)
        let args: [String: Any] = ["operation":"act","session":"test","snapshot":snap,"steps":[["control":2]]]
        let pending = Task { await browser.run(args) { true } }
        try await wait("Missing review") { browser.review != nil }
        _ = try await browser.web?.evaluateJavaScript("document.querySelector('button').textContent='Different action'")
        browser.decide(true,id:browser.review!.id)
        let changed = await pending.value
        XCTAssertNotNil(changed["error"])
        let fresh = await run(browser,"read")
        var active = true
        let waiting = Task { await browser.run(args.merging(["snapshot":fresh["snapshot"]!]) { _,new in new }) { active } }
        try await wait("Missing cancellation review") { browser.review != nil }
        active = false
        browser.decide(true,id:browser.review!.id)
        let cancelled = await waiting.value
        XCTAssertNotNil(cancelled["error"])
        let after = await run(browser,"read")
        XCTAssertTrue((after["text"] as? String)?.contains("Original setting") == true)
    }

    func testHandoffSurface() async throws {
        let browser = fixture()
        defer { browser.close() }
        _ = try await open(browser)
        browser.takeControl(reason: "Choose your delivery day, then hand the page back to me.")
        let review = try XCTUnwrap(browser.review)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: BrowserReviewView(browser: browser, request: review))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        let config = WKSnapshotConfiguration()
        config.afterScreenUpdates = true
        let website = try await XCTUnwrap(browser.web).takeSnapshot(configuration: config)
        XCTAssertGreaterThan(website.size.width, 100)
        try await Task.sleep(for: .milliseconds(350))
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let preview = XCTAttachment(image: image)
        preview.name = "Browser handoff"
        preview.lifetime = .keepAlways
        add(preview)
        XCTAssertTrue(browser.web?.window === window)
    }

    func testTakeoverPausesAgentAndReturnsSamePage() async throws {
        let browser = fixture()
        defer { browser.close() }
        let first = try await open(browser)
        browser.takeControl()
        let resume = Task { await run(browser,"read") }
        let page = try XCTUnwrap(browser.web)
        _ = try await page.evaluateJavaScript("document.querySelector('#status').textContent='Finished verification'")
        browser.decide(true,id:try XCTUnwrap(browser.review?.id))
        let resumed = await resume.value
        XCTAssertTrue((resumed["text"] as? String)?.contains("Finished verification") == true)
        let stale = await run(browser,"act",["snapshot":first["snapshot"] ?? "","steps":[["control":2]]])
        XCTAssertNotNil(stale["error"])
        let help = Task { await run(browser,"handoff",["reason":"Finish the verification challenge on this page."]) }
        try await wait("Missing private handoff") { browser.review?.manual == true }
        XCTAssertEqual(browser.review?.details.first,"Finish the verification challenge on this page.")
        _ = try await page.evaluateJavaScript("document.body.innerHTML='<input type=password value=private-token>'")
        browser.decide(true,id:browser.review!.id)
        let privatePage = await help.value
        XCTAssertEqual(privatePage["handoff"] as? Bool,true)
        XCTAssertFalse(String(describing: privatePage).contains("private-token"))
    }
}
