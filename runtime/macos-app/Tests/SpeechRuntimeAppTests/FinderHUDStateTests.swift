import Foundation
import XCTest
@testable import SpeechRuntimeApp

/// Pure HUD math behind the floating Finder panel: summary progress,
/// auto-dismiss and problem detection.
final class FinderHUDStateTests: XCTestCase {
    private func job(_ state: FinderJob.State, progress: Double = 0) -> FinderJob {
        var job = FinderJob(id: UUID(),
                            source: URL(fileURLWithPath: "/tmp/\(UUID().uuidString).wav"),
                            model: "test-model")
        job.state = state
        job.progress = progress
        return job
    }

    func testEmptyQueueHasZeroProgressAndNeverAutoDismisses() {
        let metrics = FinderHUDMetrics.summary(jobs: [])
        XCTAssertEqual(metrics.completed, 0)
        XCTAssertEqual(metrics.total, 0)
        XCTAssertEqual(metrics.progress, 0, accuracy: 1e-9)
        XCTAssertFalse(FinderHUDMetrics.shouldAutoDismiss(jobs: []))
        XCTAssertFalse(FinderHUDMetrics.hasProblems(jobs: []))
    }

    func testSummaryCountsFinishedJobsPlusActiveProgress() {
        let jobs = [
            job(.queued),
            job(.checkingService),
            job(.decoding, progress: 0.25),
            job(.transcribing, progress: 0.5),
            job(.complete),
            job(.cancelled),
        ]
        let metrics = FinderHUDMetrics.summary(jobs: jobs)
        XCTAssertEqual(metrics.total, 6)
        XCTAssertEqual(metrics.completed, 2)
        XCTAssertEqual(metrics.progress, (2.0 + 0.25 + 0.5) / 6.0, accuracy: 1e-9)
    }

    func testActiveJobProgressAloneDrivesPartialProgress() {
        let metrics = FinderHUDMetrics.summary(jobs: [job(.transcribing, progress: 0.4), job(.checkingService)])
        XCTAssertEqual(metrics.completed, 0)
        XCTAssertEqual(metrics.total, 2)
        XCTAssertEqual(metrics.progress, 0.2, accuracy: 1e-9)
    }

    func testAutoDismissRequiresOnlyFinishedJobsAndNoFailures() {
        XCTAssertTrue(FinderHUDMetrics.shouldAutoDismiss(jobs: [job(.complete), job(.cancelled)]))
        XCTAssertFalse(FinderHUDMetrics.shouldAutoDismiss(jobs: [job(.complete), job(.failed)]),
                       "failed jobs keep the HUD open")
        XCTAssertFalse(FinderHUDMetrics.shouldAutoDismiss(jobs: [job(.complete), job(.queued)]))
        XCTAssertFalse(FinderHUDMetrics.shouldAutoDismiss(jobs: [job(.checkingService)]))
        XCTAssertFalse(FinderHUDMetrics.shouldAutoDismiss(jobs: [job(.transcribing, progress: 0.9)]))
    }

    func testHasProblemsDetectsFailedAndCancelled() {
        XCTAssertTrue(FinderHUDMetrics.hasProblems(jobs: [job(.complete), job(.failed)]))
        XCTAssertTrue(FinderHUDMetrics.hasProblems(jobs: [job(.cancelled)]))
        XCTAssertFalse(FinderHUDMetrics.hasProblems(jobs: [job(.complete), job(.completeWithWarning)]))
    }

    func testCompletionNotificationPicksTitleFromQueueOutcome() {
        XCTAssertEqual(FinderHUDMetrics.completionNotification(jobs: []).titleKey, nil)
        XCTAssertNil(FinderHUDMetrics.completionNotification(jobs: [job(.cancelled)]).titleKey,
                     "a queue that was only ever cancelled stays silent")

        let done = FinderHUDMetrics.completionNotification(jobs: [job(.complete), job(.completeWithWarning)])
        XCTAssertEqual(done.titleKey, "finder.notification.done")
        XCTAssertEqual(done.completed, 2)
        XCTAssertEqual(done.failed, 0)

        let failed = FinderHUDMetrics.completionNotification(
            jobs: [job(.complete), job(.failed), job(.failed), job(.cancelled)])
        XCTAssertEqual(failed.titleKey, "finder.notification.failed")
        XCTAssertEqual(failed.failed, 2)
        XCTAssertEqual(failed.completed, 1)
    }

    // MARK: Floating pill layout (FinderPillLayout)

    func testPillCollapsedTextForEmptyQueue() {
        let info = FinderPillLayout.collapsedText(jobs: [], readinessError: nil)
        XCTAssertEqual(info.key, "finder.pill.collapsed")
        XCTAssertEqual(info.count, 0)
        XCTAssertEqual(info.percent, 0, accuracy: 1e-9)

        let rows = FinderPillLayout.rows(jobs: [])
        XCTAssertNil(rows.current)
        XCTAssertTrue(rows.others.isEmpty)
        XCTAssertEqual(rows.hidden, 0)
    }

    func testPillWindowSizeUsesBoundedCollapsedAndExpandedFrames() {
        XCTAssertEqual(FinderPillLayout.windowSize(expanded: false), CGSize(width: 360, height: 68))
        XCTAssertEqual(FinderPillLayout.windowSize(expanded: true), CGSize(width: 420, height: 360))
    }

    func testPillCollapsedTextPrefersServiceOffThenDone() {
        // A readiness failure is the loudest state, regardless of job progress.
        let off = FinderPillLayout.collapsedText(jobs: [job(.transcribing, progress: 0.4)],
                                                 readinessError: "service down")
        XCTAssertEqual(off.key, "finder.pill.serviceOff")
        XCTAssertEqual(off.count, 1)
        XCTAssertEqual(off.percent, 0, accuracy: 1e-9)

        // A cleanly drained queue reports how many files were processed.
        let done = FinderPillLayout.collapsedText(jobs: [job(.complete), job(.completeWithWarning)],
                                                  readinessError: nil)
        XCTAssertEqual(done.key, "finder.pill.done")
        XCTAssertEqual(done.count, 2)
        XCTAssertEqual(done.percent, 100, accuracy: 1e-9)

        // Failed jobs keep the live line (and the pill open), never the done line.
        let failed = FinderPillLayout.collapsedText(jobs: [job(.failed)], readinessError: nil)
        XCTAssertEqual(failed.key, "finder.pill.collapsed")
    }

    func testPillRowsFeatureActiveJobAndKeepQueueOrder() {
        let queued1 = job(.queued)
        let active = job(.transcribing, progress: 0.5)
        let queued2 = job(.queued)
        let jobs = [queued1, active, queued2]

        let rows = FinderPillLayout.rows(jobs: jobs)
        XCTAssertEqual(rows.current?.id, active.id)
        XCTAssertEqual(rows.others.map(\.id), [queued1.id, queued2.id])
        XCTAssertEqual(rows.hidden, 0)

        let info = FinderPillLayout.collapsedText(jobs: jobs, readinessError: nil)
        XCTAssertEqual(info.count, 3)
        XCTAssertEqual(info.percent, (0.5 / 3.0) * 100, accuracy: 1e-9)
    }

    func testPillRowsFallBackToFirstFailedWhenNothingInFlight() {
        let failed1 = job(.failed)
        let failed2 = job(.failed)
        let rows = FinderPillLayout.rows(jobs: [failed1, failed2])
        XCTAssertEqual(rows.current?.id, failed1.id)
        XCTAssertEqual(rows.others.map(\.id), [failed2.id])
        XCTAssertEqual(rows.hidden, 0)
    }

    func testPillRowsSummarizeNineJobsIntoMoreLine() {
        let active = job(.decoding, progress: 0.2)
        let rest = (0..<8).map { _ in job(.queued) }
        let rows = FinderPillLayout.rows(jobs: [active] + rest)
        XCTAssertEqual(rows.current?.id, active.id)
        // More than six jobs: the featured card plus four compact rows,
        // everything else collapsed into the "and N more" line.
        XCTAssertEqual(rows.others.count, 4)
        XCTAssertEqual(rows.hidden, 4)
    }
}
