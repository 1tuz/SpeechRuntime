import Foundation

/// Presentation only. ASR segment boundaries and raw text remain untouched.
public enum TranscriptPresentation {
    /// Show a label once per paragraph/source/speaker. Unknown speaker IDs
    /// must never be treated as evidence that two distinct speakers are equal.
    public static func needsLabel(previous: TranscriptFormattingSegment?, current: TranscriptFormattingSegment,
                                  separator: String) -> Bool {
        guard let previous else { return true }
        return previous.source != current.source || previous.speakerID != current.speakerID
            || separator.contains("\n")
    }

    /// A diagnostic signal, not a deletion rule. Genuine short English turns
    /// (including "OK") must survive. Duration comes from VAD, not wall time.
    public static func isShortLatinTurn(_ segment: TranscriptFormattingSegment, maximumMs: UInt64 = 450) -> Bool {
        guard let start = segment.speechStartMs, let end = segment.lastVoiceMs,
              end >= start, end - start <= maximumMs else { return false }
        let letters = segment.rawText.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        return !letters.isEmpty && letters.count <= 8 && letters.allSatisfy {
            (65...90).contains($0.value) || (97...122).contains($0.value)
        }
    }
}
