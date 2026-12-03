import XCTest
@testable import SRCLI

private actor PipelineGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if released { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        released = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

private actor PipelineCallCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

final class FileTranscriptionPipelineTests: XCTestCase {
    private enum ExpectedFailure: Error { case request }

    func testFirstSubmissionReturnsWhileItsRequestIsStillRunning() async throws {
        let gate = PipelineGate()
        let submitted = expectation(description: "decoder can continue after submitting a chunk")
        let started = expectation(description: "transcription request started")
        let task = Task {
            var pipeline = FileTranscriptionPipeline<Int> { samples in
                started.fulfill()
                await gate.wait()
                return samples.count
            }
            let previous = try await pipeline.submit([1])
            XCTAssertNil(previous)
            submitted.fulfill()
            return try await pipeline.finish()
        }

        await fulfillment(of: [submitted, started], timeout: 2)
        await gate.release()
        let result = try await task.value
        XCTAssertEqual(result, 1)
    }

    func testSubsequentSubmissionPreservesResultOrder() async throws {
        var pipeline = FileTranscriptionPipeline<Int> { samples in Int(samples[0]) }
        let initial = try await pipeline.submit([1])
        let first = try await pipeline.submit([2])
        let second = try await pipeline.finish()

        XCTAssertNil(initial)
        XCTAssertEqual(first, 1)
        XCTAssertEqual(second, 2)
    }

    func testFailedRequestPreventsTheNextChunkFromStarting() async throws {
        let calls = PipelineCallCounter()
        var pipeline = FileTranscriptionPipeline<Int> { _ in
            await calls.increment()
            throw ExpectedFailure.request
        }
        let initial = try await pipeline.submit([1])
        XCTAssertNil(initial)
        do {
            _ = try await pipeline.submit([2])
            XCTFail("The failed request must stop the file")
        } catch ExpectedFailure.request {
        }
        let count = await calls.count
        XCTAssertEqual(count, 1)
    }

    func testCancellingFileTaskCancelsItsActiveRequest() async throws {
        let gate = PipelineGate()
        let started = expectation(description: "request started")
        let cancelled = expectation(description: "active request cancelled")
        let fileTask = Task { () throws -> Int? in
            var pipeline = FileTranscriptionPipeline<Int> { _ in
                started.fulfill()
                return try await withTaskCancellationHandler {
                    await gate.wait()
                    try Task.checkCancellation()
                    return 1
                } onCancel: {
                    cancelled.fulfill()
                }
            }
            _ = try await pipeline.submit([1])
            return try await pipeline.finish()
        }

        await fulfillment(of: [started], timeout: 2)
        fileTask.cancel()
        await fulfillment(of: [cancelled], timeout: 1)
        await gate.release()
        do {
            _ = try await fileTask.value
            XCTFail("Cancellation must stop transcription")
        } catch is CancellationError {
        }
    }
}
