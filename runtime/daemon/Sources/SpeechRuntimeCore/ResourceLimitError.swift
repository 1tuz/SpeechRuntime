import Foundation

/// A request exceeded a process or operation resource bound.
/// Capacity exhaustion is retryable; permanent request-size limits are not.
struct ResourceLimitError: Error, CustomStringConvertible, LocalizedError {
    let description: String
    let status: Int
    let retryAfter: String?

    init(_ description: String, status: Int = 503, retryAfter: String? = "1") {
        self.description = description
        self.status = status
        self.retryAfter = retryAfter
    }

    var errorDescription: String? { description }
}
