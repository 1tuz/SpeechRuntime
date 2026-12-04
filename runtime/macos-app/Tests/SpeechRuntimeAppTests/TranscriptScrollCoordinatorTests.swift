#if os(macOS)
import AppKit
import XCTest
@testable import SpeechRuntimeApp

@MainActor
final class TranscriptScrollCoordinatorTests: XCTestCase {
    func testViewportShrinkKeepsFollowingNewTranscriptText() {
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 320, height: 160)
        scroll.contentView.postsBoundsChangedNotifications = true
        guard let textView = scroll.documentView as? NSTextView else {
            return XCTFail("Expected text view")
        }
        textView.frame = NSRect(x: 0, y: 0, width: 320, height: 600)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 440))
        let coordinator = TranscriptScrollCoordinator()
        coordinator.track(scroll)
        XCTAssertTrue(coordinator.isFollowingBottom)

        scroll.contentView.setBoundsSize(NSSize(width: 320, height: 100))
        XCTAssertGreaterThan(scroll.documentView!.bounds.maxY - scroll.contentView.bounds.maxY, 24)
        NotificationCenter.default.post(name: NSView.boundsDidChangeNotification,
                                        object: scroll.contentView)
        XCTAssertTrue(coordinator.isFollowingBottom,
                      "A warning or resize must not turn off automatic transcript following")
    }

    func testUserScrollAwayPausesFollowingUntilBottomIsReachedAgain() {
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 320, height: 160)
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.documentView?.frame = NSRect(x: 0, y: 0, width: 320, height: 600)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 440))
        let coordinator = TranscriptScrollCoordinator()
        coordinator.track(scroll)
        XCTAssertTrue(coordinator.isFollowingBottom)

        scroll.contentView.scroll(to: .zero)
        NotificationCenter.default.post(name: NSView.boundsDidChangeNotification,
                                        object: scroll.contentView)
        XCTAssertFalse(coordinator.isFollowingBottom)

        scroll.contentView.scroll(to: NSPoint(x: 0, y: 440))
        NotificationCenter.default.post(name: NSView.boundsDidChangeNotification,
                                        object: scroll.contentView)
        XCTAssertTrue(coordinator.isFollowingBottom)
    }
}
#endif
