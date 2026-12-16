import XCTest
@testable import UsageCore

final class AppLinkTests: XCTestCase {
    func testLinksSurviveTheTripThroughAURL() {
        let links: [AppLink] = [.dashboard(account: nil), .dashboard(account: "a1b2c3d4"),
                                .settings(account: nil), .settings(account: "default")]
        for link in links {
            XCTAssertEqual(AppLink(url: link.url), link, link.url.absoluteString)
        }
    }

    func testTheURLsUseTheAppsOwnScheme() {
        XCTAssertEqual(AppLink.dashboard(account: "a1b2c3d4").url.absoluteString, "claudeusage://dashboard?account=a1b2c3d4")
        XCTAssertEqual(AppLink.settings(account: nil).url.absoluteString, "claudeusage://settings")
    }

    func testOtherLinksAreIgnored() {
        for text in ["https://claude.ai/settings", "claudeusage://delete", "claudeusage:", "mailto:someone"] {
            XCTAssertNil(URL(string: text).flatMap(AppLink.init(url:)), text)
        }
    }

    func testABlankAccountMeansTheMainOne() {
        XCTAssertEqual(URL(string: "claudeusage://dashboard?account=").flatMap(AppLink.init(url:)), .dashboard(account: nil))
    }
}
