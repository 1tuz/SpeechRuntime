#if os(macOS)
import Foundation

struct LiveRepairProposal {
    let range: NSRange
    let observed: String
    let replacement: String
    let reason: String

    init?(json: [String: Any]) {
        guard let start = json["start"] as? Int,
              let length = json["length"] as? Int,
              length > 0,
              let observed = json["observed"] as? String, !observed.isEmpty,
              let replacement = json["replacement"] as? String, !replacement.isEmpty,
              let reason = json["reason"] as? String else { return nil }
        self.range = NSRange(location: start, length: length)
        self.observed = observed
        self.replacement = replacement
        self.reason = reason
    }
}

@MainActor
extension LiveTranscriptionModel {
    func applyRepair(_ proposal: LiveRepairProposal) -> Bool {
        let current = text as NSString
        guard proposal.range.location >= 0,
              NSMaxRange(proposal.range) <= current.length,
              current.substring(with: proposal.range) == proposal.observed,
              let correction = try? LiveTranscriptCorrection(
            text: text,
            range: proposal.range,
            replacement: proposal.replacement
        ) else { return false }
        return applyCorrection(correction)
    }
}
#endif
