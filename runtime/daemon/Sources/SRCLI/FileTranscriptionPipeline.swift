/// Keeps one file request in flight while the caller decodes the next chunk.
/// A second submission waits for the previous result, bounding buffered audio.
struct FileTranscriptionPipeline<Result: Sendable> {
    private let transcribe: @Sendable ([Float]) async throws -> Result
    private var inFlight: Task<Result, Error>?

    init(transcribe: @escaping @Sendable ([Float]) async throws -> Result) {
        self.transcribe = transcribe
    }

    mutating func submit(_ samples: [Float]) async throws -> Result? {
        let previous: Result?
        if let inFlight {
            previous = try await awaitRequest(inFlight)
        } else {
            previous = nil
        }
        try Task.checkCancellation()
        let transcribe = self.transcribe
        inFlight = Task { try await transcribe(samples) }
        return previous
    }

    mutating func finish() async throws -> Result? {
        let current = inFlight
        inFlight = nil
        guard let current else { return nil }
        return try await awaitRequest(current)
    }

    mutating func cancel() async {
        inFlight?.cancel()
        _ = try? await inFlight?.value
        inFlight = nil
    }

    private func awaitRequest(_ request: Task<Result, Error>) async throws -> Result {
        try await withTaskCancellationHandler {
            try await request.value
        } onCancel: {
            request.cancel()
        }
    }
}
