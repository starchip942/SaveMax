import UIKit
import XCTest

/// Uses the app like a person would, with public posts. What ends up in Photos is checked afterwards by
/// check_photos.sh, from outside the simulator.
final class SaveMaxTests: XCTestCase {
    private let app = XCUIApplication()
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    override func setUp() { continueAfterFailure = true }

    private func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    /// The questions iOS asks: pasting, and adding to Photos.
    private func allow(for seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            for label in ["Allow Paste", "Allow", "OK", "Allow Full Access"] where springboard.buttons[label].exists {
                springboard.buttons[label].tap()
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    private func text(_ words: String) -> XCUIElement {
        app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", words)).firstMatch
    }

    private func finish(_ name: String, wait: TimeInterval) {
        let end = Date().addingTimeInterval(wait)
        while Date() < end, app.buttons["Stop"].firstMatch.exists { Thread.sleep(forTimeInterval: 1) }
        shot(name)
        for t in app.staticTexts.allElementsBoundByIndex.prefix(40) { print("SCREEN \(name): \(t.label)") }
    }

    /// Copy a link, open the app: it has to save without another tap.
    private func copyAndOpen(_ link: String, _ name: String, wait: TimeInterval = 150, pick: Int? = nil) {
        app.launchArguments = ["-tab", "single"]
        app.terminate()
        UIPasteboard.general.string = link
        app.launch()
        allow(for: 8)
        XCTAssertTrue(app.buttons["Stop"].firstMatch.exists || text("saved to Photos").exists || app.buttons["Try again"].exists || app.buttons["Picture 1"].exists, "\(name): didn't start by itself")
        if let pick {
            let first = app.buttons["Picture 1"].firstMatch
            XCTAssertTrue(first.waitForExistence(timeout: 90), "\(name): no picture picker")
            Thread.sleep(forTimeInterval: 6)   // the pictures load
            if pick > 0 { first.tap() }
            shot(name + "-picker")
            let save = app.buttons.containing(NSPredicate(format: "label BEGINSWITH 'Save '")).firstMatch
            print("SCREEN \(name): picker says \(save.label)")
            save.tap()
        }
        finish(name, wait: wait)
        XCTAssertTrue(text("saved to Photos").exists, "\(name): not saved")
    }

    func test1TikTokVideo() { copyAndOpen("https://www.tiktok.com/@nasa/video/7710449624397450509", "tiktok-video") }
    func test1TikTokPhotos() { copyAndOpen("https://www.tiktok.com/@nasa/photo/7720374260904037646", "tiktok-photos", pick: 1) }
    func test2XVideo() { copyAndOpen("https://x.com/BrooklynNets/status/1349794411333394432", "x-video") }
    func test2InstagramReel() { copyAndOpen("https://www.instagram.com/p/DhDcixoBYKn/", "instagram-video", wait: 400) }
    func test2InstagramCarousel() { copyAndOpen("https://www.instagram.com/p/DglmiDRjKE5/", "instagram-carousel", pick: 0) }
    func test2YouTube() { copyAndOpen("https://www.youtube.com/watch?v=jNQXAC9IVRw", "youtube-video") }

    /// A post that waits for a choice of pictures doesn't hold up the next link.
    func test1NextLinkWhileChoosing() {
        app.launchArguments = ["-tab", "single"]
        app.terminate()
        UIPasteboard.general.string = "https://www.instagram.com/p/DglmiDRjKE5/"
        app.launch()
        allow(for: 8)
        XCTAssertTrue(app.buttons["Picture 1"].firstMatch.waitForExistence(timeout: 90), "no picture picker")
        XCUIDevice.shared.press(.home)
        UIPasteboard.general.string = "https://x.com/BrooklynNets/status/1349794411333394432"
        app.activate()
        allow(for: 8)
        XCTAssertTrue(text("Video saved to Photos").waitForExistence(timeout: 120), "the next link waited for the picker")
        shot("next-link")
        XCTAssertTrue(app.buttons["Picture 1"].firstMatch.exists, "the picker is gone")
        app.swipeUp()   // below the pictures
        app.buttons["Stop"].firstMatch.tap()
        XCTAssertTrue(text("Stopped").waitForExistence(timeout: 5), "didn't stop")
    }

    private func bulk(_ site: String, _ entries: [String], newest10: Bool, _ name: String, extra: [String] = []) {
        app.launchArguments = ["-tab", "bulk"] + extra
        app.terminate()
        app.launch()
        allow(for: 3)
        app.segmentedControls.buttons[site].tap()
        for (n, entry) in entries.enumerated() {
            if n > 0 { app.buttons["Add"].tap() }
            let field = app.textFields.element(boundBy: n)
            field.tap()
            field.typeText(entry)
        }
        app.swipeUp()
        if newest10 {
            app.buttons.containing(NSPredicate(format: "label CONTAINS 'From each profile'")).firstMatch.tap()
            app.buttons["Newest 10"].firstMatch.tap()
        }
        shot(name + "-filled")
        app.buttons.containing(NSPredicate(format: "label BEGINSWITH 'Save '")).firstMatch.tap()
        allow(for: 5)
        shot(name + "-running")
        finish(name, wait: 420)
        // Posts saved by an earlier test are skipped, so the number differs.
        let count = app.staticTexts.allElementsBoundByIndex.map(\.label).first { $0.lowercased().hasSuffix(" saved") }?.split(separator: " ") ?? []
        XCTAssertTrue(count.count == 4 && count[0] == count[2] && count[0] != "0", "\(name): not everything was saved")
    }

    func test3BulkTikTokProfile() { bulk("TikTok", ["nasa"], newest10: true, "bulk-tiktok") }
    /// In 720p, because the simulator is too slow to convert ten videos.
    func test3BulkInstagramProfile() { bulk("Instagram", ["nasawebb"], newest10: true, "bulk-instagram", extra: ["-quality", "720"]) }
    func test3BulkX() {
        bulk("X", ["https://x.com/BrooklynNets/status/1349794411333394432", "https://x.com/historyinmemes/status/1790637656616943991"], newest10: false, "bulk-x")
    }

    func test4SettingsAndSignIn() {
        app.launchArguments = ["-tab", "single"]
        for site in ["Instagram", "TikTok"] {
            app.terminate()
            app.launch()
            allow(for: 3)
            app.navigationBars.buttons.element(boundBy: app.navigationBars.buttons.count - 1).tap()
            XCTAssertTrue(app.buttons["Sign in to \(site)"].waitForExistence(timeout: 5))
            shot("settings")
            app.buttons["Sign in to \(site)"].tap()
            XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 20), "\(site): no sign-in page")
            let words = app.webViews.staticTexts.firstMatch   // TikTok's buttons don't always count as buttons
            let loaded = words.waitForExistence(timeout: 60)
            Thread.sleep(forTimeInterval: 5)
            shot("sign-in-\(site)")
            // Instagram answers GitHub's Macs with an empty page, in Safari too.
            if site == "Instagram" && !loaded { print("SCREEN sign-in: Instagram sent an empty page"); continue }
            XCTAssertTrue(loaded, "\(site): the sign-in page stayed empty")
        }
    }
}
