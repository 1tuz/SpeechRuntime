import Foundation

/// One immutable ASR final plus the VAD metadata that belongs to its stream.
/// Timestamps are offsets in that stream's 16 kHz sample clock, in milliseconds.
public struct TranscriptFormattingSegment: Codable, Equatable, Sendable {
    public let rawText: String
    public let source: String?
    public let streamID: String?
    public let speechStartMs: UInt64?
    public let lastVoiceMs: UInt64?
    public let endReason: String?
    public let speakerID: String?

    enum CodingKeys: String, CodingKey {
        case rawText = "raw_text"
        case source
        case streamID = "stream_id"
        case speechStartMs = "speech_start_ms"
        case lastVoiceMs = "last_voice_ms"
        case endReason = "end_reason"
        case speakerID = "speaker_id"
    }

    public init(rawText: String, source: String? = nil, streamID: String? = nil,
                speechStartMs: UInt64? = nil, lastVoiceMs: UInt64? = nil,
                endReason: String? = nil, speakerID: String? = nil) {
        self.rawText = rawText
        self.source = source
        self.streamID = streamID
        self.speechStartMs = speechStartMs
        self.lastVoiceMs = lastVoiceMs
        self.endReason = endReason
        self.speakerID = speakerID
    }
}

public struct TranscriptFormattingOptions: Codable, Equatable, Sendable {
    public let cleanup: Bool
    public let paragraphPauseMs: UInt64
    public let applyDictionary: Bool

    enum CodingKeys: String, CodingKey {
        case cleanup
        case paragraphPauseMs = "paragraph_pause_ms"
        case applyDictionary = "apply_dictionary"
    }

    public init(cleanup: Bool = false, paragraphPauseMs: UInt64 = 2_000,
                applyDictionary: Bool = false) {
        self.cleanup = cleanup
        self.paragraphPauseMs = paragraphPauseMs
        self.applyDictionary = applyDictionary
    }
}

public struct FormattedTranscriptSegment: Codable, Equatable, Sendable {
    public let rawText: String
    public let formattedText: String
    public let source: String?
    public let streamID: String?
    public let speechStartMs: UInt64?
    public let lastVoiceMs: UInt64?
    public let endReason: String?
    public let speakerID: String?
    /// Measured VAD silence from the previous final in the same stream.
    public let pauseBeforeMs: UInt64?

    enum CodingKeys: String, CodingKey {
        case rawText = "raw_text"
        case formattedText = "formatted_text"
        case source
        case streamID = "stream_id"
        case speechStartMs = "speech_start_ms"
        case lastVoiceMs = "last_voice_ms"
        case endReason = "end_reason"
        case speakerID = "speaker_id"
        case pauseBeforeMs = "pause_before_ms"
    }

    public init(rawText: String, formattedText: String, source: String?, streamID: String?,
                speechStartMs: UInt64?, lastVoiceMs: UInt64?, endReason: String?,
                speakerID: String?, pauseBeforeMs: UInt64?) {
        self.rawText = rawText
        self.formattedText = formattedText
        self.source = source
        self.streamID = streamID
        self.speechStartMs = speechStartMs
        self.lastVoiceMs = lastVoiceMs
        self.endReason = endReason
        self.speakerID = speakerID
        self.pauseBeforeMs = pauseBeforeMs
    }
}

/// Deterministic transcript layout. It preserves the input verbatim in `rawText`;
/// `formattedText` changes only through requested whitespace cleanup, exact
/// dictionary replacements, and paragraph separators backed by VAD metadata.
public struct TranscriptFormattingResult: Codable, Equatable, Sendable {
    public let rawText: String
    public let formattedText: String
    public let segments: [FormattedTranscriptSegment]
    public let dictionaryRevision: Int?
    public let edits: [TextEdit]
    public let warnings: [String]

    enum CodingKeys: String, CodingKey {
        case rawText = "raw_text"
        case formattedText = "formatted_text"
        case segments
        case dictionaryRevision = "dictionary_revision"
        case edits
        case warnings
    }

    public init(rawText: String, formattedText: String, segments: [FormattedTranscriptSegment],
                dictionaryRevision: Int?, edits: [TextEdit], warnings: [String]) {
        self.rawText = rawText
        self.formattedText = formattedText
        self.segments = segments
        self.dictionaryRevision = dictionaryRevision
        self.edits = edits
        self.warnings = warnings
    }
}

public enum TranscriptFormatter {
    public static let maximumCharacters = 1_000_000
    public static let maximumSegments = 20_000
    public static let maximumTokens = 200_000

    /// Shared pause calculation and paragraph rule for batch and live clients.
    /// The caller supplies the original separator; it is replaced only when
    /// whitespace separates the two exact raw segments.
    public static func separatorBefore(
        previous: TranscriptFormattingSegment?, current: TranscriptFormattingSegment,
        originalSeparator: String, paragraphPauseMs: UInt64
    ) -> (text: String, pauseMs: UInt64?) {
        guard let previous else { return (originalSeparator, nil) }
        let pause: UInt64? = {
            guard let stream = current.streamID, stream == previous.streamID,
                  current.source == previous.source, previous.endReason == "silence",
                  let start = current.speechStartMs, let voiceEnd = previous.lastVoiceMs,
                  start >= voiceEnd else { return nil }
            return start - voiceEnd
        }()
        let sourceChanged = previous.source != current.source
        let speakerChanged = previous.speakerID != nil && current.speakerID != nil
            && previous.speakerID != current.speakerID
        let pauseBreak = pause.map { $0 >= paragraphPauseMs } ?? false
        guard (sourceChanged || speakerChanged || pauseBreak),
              originalSeparator.allSatisfy(\.isWhitespace) else {
            return (originalSeparator, pause)
        }
        return ("\n\n", pause)
    }

    public static func format(
        rawText: String,
        segments suppliedSegments: [TranscriptFormattingSegment] = [],
        document: DictionaryDocument? = nil,
        options: TranscriptFormattingOptions = .init()
    ) throws -> TranscriptFormattingResult {
        guard rawText.count <= maximumCharacters else {
            throw DictionaryError.invalid("transcript exceeds 1,000,000 characters")
        }
        let inputs = suppliedSegments.isEmpty
            ? [TranscriptFormattingSegment(rawText: rawText)] : suppliedSegments
        guard inputs.count <= maximumSegments,
              inputs.reduce(0, { $0 + $1.rawText.count }) <= maximumCharacters else {
            throw DictionaryError.invalid("transcript has too many segments or characters")
        }
        if options.applyDictionary, document == nil {
            throw DictionaryError.invalid("dictionary application requires a dictionary document")
        }

        let dictionary = document ?? DictionaryDocument()
        var formatted: [FormattedTranscriptSegment] = []
        var edits: [TextEdit] = []
        var warnings: [String] = []
        var dictionaryRevision: Int?
        var previousByStream: [String: TranscriptFormattingSegment] = [:]
        var previousFormatted: FormattedTranscriptSegment?
        var output = ""
        let source = rawText as NSString
        var sourceCursor = 0

        for segment in inputs where !segment.rawText.isEmpty {
            let searchRange = NSRange(location: sourceCursor, length: source.length - sourceCursor)
            let sourceRange = source.range(of: segment.rawText, options: [], range: searchRange)
            guard sourceRange.location != NSNotFound else {
                throw DictionaryError.invalid("format segments must match raw_text in order and without overlap")
            }
            let previous = segment.streamID.flatMap { previousByStream[$0] }

            let result: NormalizationResult
            if options.applyDictionary || options.cleanup {
                result = try TranscriptNormalizer.normalize(
                    segment.rawText, document: dictionary,
                    cleanup: options.cleanup, suggestSimilar: false, suggestRepairs: false,
                    maxCharacters: maximumCharacters, maxTokens: maximumTokens
                )
                dictionaryRevision = options.applyDictionary ? result.dictionaryRevision : dictionaryRevision
                warnings.append(contentsOf: result.warnings)
                edits.append(contentsOf: result.edits.map {
                    TextEdit(start: $0.start + sourceRange.location, length: $0.length,
                             from: $0.from, to: $0.to, reason: $0.reason)
                })
            } else {
                result = NormalizationResult(rawText: segment.rawText, text: segment.rawText,
                                             dictionaryRevision: dictionary.revision,
                                             edits: [], suggestions: [], warnings: [])
            }

            if let previousFormatted {
                let hasSeparator = sourceRange.location > sourceCursor
                let separatorRange = NSRange(location: sourceCursor,
                                             length: sourceRange.location - sourceCursor)
                let originalSeparator = source.substring(with: separatorRange)
                let previousInput = TranscriptFormattingSegment(
                    rawText: previousFormatted.rawText, source: previousFormatted.source,
                    streamID: previousFormatted.streamID,
                    speechStartMs: previousFormatted.speechStartMs,
                    lastVoiceMs: previousFormatted.lastVoiceMs,
                    endReason: previousFormatted.endReason, speakerID: previousFormatted.speakerID
                )
                let boundary = Self.separatorBefore(previous: previousInput, current: segment,
                    originalSeparator: hasSeparator ? originalSeparator : "",
                    paragraphPauseMs: options.paragraphPauseMs)
                output += boundary.text
            } else {
                output += source.substring(with: NSRange(location: sourceCursor,
                                                         length: sourceRange.location - sourceCursor))
            }
            output += result.text
            sourceCursor = NSMaxRange(sourceRange)
            let item = FormattedTranscriptSegment(
                rawText: segment.rawText, formattedText: result.text,
                source: segment.source, streamID: segment.streamID,
                speechStartMs: segment.speechStartMs, lastVoiceMs: segment.lastVoiceMs,
                endReason: segment.endReason, speakerID: segment.speakerID,
                pauseBeforeMs: Self.separatorBefore(previous: previous, current: segment,
                    originalSeparator: " ", paragraphPauseMs: options.paragraphPauseMs).pauseMs
            )
            formatted.append(item)
            previousFormatted = item
            if let streamID = segment.streamID { previousByStream[streamID] = segment }
        }

        output += source.substring(from: sourceCursor)
        return TranscriptFormattingResult(
            rawText: rawText, formattedText: output, segments: formatted,
            dictionaryRevision: dictionaryRevision,
            edits: edits.sorted { $0.start < $1.start }, warnings: warnings
        )
    }
}
