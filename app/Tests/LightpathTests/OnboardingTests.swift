import Foundation
import LightpathCore
import XCTest
@testable import LightpathKit

@MainActor
final class OnboardingTests: XCTestCase {
    // Reopening before Accessibility is granted must resume onboarding, while upgraded users keep didShowWelcome and launcher tips stop after three empty opens.
    func testOnboardingLifecycleAndLauncherTipBudget() throws {
        let suite = "dev.zhaohua.lightpath.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let fresh = OnboardingState(defaults: defaults)
        XCTAssertFalse(fresh.hasCompletedOnboarding)
        XCTAssertTrue(fresh.shouldShowDialogTip)
        XCTAssertFalse(fresh.beginLauncherEmptyPresentation())

        fresh.markOnboardingCompleted()
        XCTAssertTrue(defaults.bool(forKey: "didShowWelcome"))

        let reloaded = OnboardingState(defaults: defaults)
        XCTAssertTrue(reloaded.hasCompletedOnboarding)
        reloaded.isPracticeActive = true
        XCTAssertFalse(reloaded.beginLauncherEmptyPresentation())
        reloaded.isPracticeActive = false

        XCTAssertTrue(reloaded.beginLauncherEmptyPresentation())
        XCTAssertTrue(reloaded.beginLauncherEmptyPresentation())
        XCTAssertTrue(reloaded.beginLauncherEmptyPresentation())
        XCTAssertFalse(reloaded.beginLauncherEmptyPresentation())
        XCTAssertTrue(OnboardingState(defaults: defaults).isLauncherTipDismissed)

        reloaded.dismissDialogTip()
        XCTAssertFalse(OnboardingState(defaults: defaults).shouldShowDialogTip)
    }

    // Step 2 must accept any real non-empty match (including pinyin initials) and ignore composing, submode, or footer-only states.
    func testPracticeMatchRequiresNonEmptyRealResult() {
        let app = SearchItem(kind: .application, id: "/System/Applications/Calculator.app",
                             title: "计算器", subtitle: "/System/Applications/Calculator.app",
                             target: "/System/Applications/Calculator.app", keyword: nil,
                             parameters: nil, highlightPositions: [], hotkey: nil,
                             historyKey: HistoryKey(kind: .application, id: "/System/Applications/Calculator.app"))
        let more = SearchItem(kind: .moreResults, id: "more", title: "More", subtitle: "",
                              target: "jsq", keyword: nil, parameters: nil, highlightPositions: [],
                              hotkey: nil, historyKey: HistoryKey(kind: .moreResults, id: "more"))

        XCTAssertNil(WelcomeWindow.practiceMatchTitle(query: "   ", items: [app], isComposing: false, inSubmode: false))
        XCTAssertNil(WelcomeWindow.practiceMatchTitle(query: "jsq", items: [app], isComposing: true, inSubmode: false))
        XCTAssertNil(WelcomeWindow.practiceMatchTitle(query: "jsq", items: [app], isComposing: false, inSubmode: true))
        XCTAssertNil(WelcomeWindow.practiceMatchTitle(query: "jsq", items: [more], isComposing: false, inSubmode: false))
        XCTAssertEqual(WelcomeWindow.practiceMatchTitle(query: "jsq", items: [app, more], isComposing: false, inSubmode: false), "计算器")
    }
}
