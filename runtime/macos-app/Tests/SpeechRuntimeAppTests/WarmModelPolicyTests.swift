import Foundation
import XCTest
@testable import SpeechRuntimeApp

/// Keep-warm policy: oversized idle timeout instead of a new daemon flag,
/// and prewarming only when the model is neither loaded nor loading nor busy.
@MainActor
final class WarmModelPolicyTests: XCTestCase {
    func testIdleSecondsWithoutKeepWarmUsesConfiguredMinutes() {
        XCTAssertEqual(WarmModelPolicy.idleSeconds(idleMinutes: 15, keepWarm: false), 900)
        XCTAssertEqual(WarmModelPolicy.idleSeconds(idleMinutes: 5, keepWarm: false), 300)
    }

    func testIdleSecondsWithKeepWarmPracticallyNeverUnloads() {
        let seconds = WarmModelPolicy.idleSeconds(idleMinutes: 15, keepWarm: true)
        XCTAssertEqual(seconds, WarmModelPolicy.keepWarmIdleSeconds)
        XCTAssertGreaterThan(seconds, 365 * 24 * 3600)
    }

    func testNeedsPrewarmOnlyForIdleUnloadedModel() {
        XCTAssertTrue(WarmModelPolicy.needsPrewarm(loaded: false, loading: false, inflight: 0))
        XCTAssertFalse(WarmModelPolicy.needsPrewarm(loaded: true, loading: false, inflight: 0))
        XCTAssertFalse(WarmModelPolicy.needsPrewarm(loaded: false, loading: true, inflight: 0))
        XCTAssertFalse(WarmModelPolicy.needsPrewarm(loaded: false, loading: false, inflight: 2))
    }

    func testKeepModelWarmToggleOnlyPersistsPreference() {
        let model = AppModel()
        let serviceEnabledBefore = UserDefaults.standard.bool(forKey: "serviceEnabled")
        // Restore the machine defaults; the toggle itself must not launch anything.
        defer {
            UserDefaults.standard.set(false, forKey: "keepModelWarm")
            UserDefaults.standard.set(serviceEnabledBefore, forKey: "serviceEnabled")
        }
        model.keepModelWarm = true
        XCTAssertTrue(UserDefaults.standard.bool(forKey: "keepModelWarm"))
        XCTAssertEqual(UserDefaults.standard.bool(forKey: "serviceEnabled"), serviceEnabledBefore)
        XCTAssertFalse(model.busy)
        XCTAssertFalse(model.running)
        XCTAssertFalse(model.prewarming)
        XCTAssertEqual(model.phase, .off)
    }
}
