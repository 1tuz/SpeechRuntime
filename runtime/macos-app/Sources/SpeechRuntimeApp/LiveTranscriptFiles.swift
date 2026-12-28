#if os(macOS)
import AppKit
import Foundation

@MainActor
enum LiveTranscriptFiles {
    static func confirmNewSession(text: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = L("live59.new.title")
        alert.informativeText = L("live59.new.body")
        alert.addButton(withTitle: L("live59.new.save"))
        alert.addButton(withTitle: L("live59.new.discard"))
        alert.addButton(withTitle: L("cancel"))
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return save(Data(text.utf8), name: "Transcript.txt")
        case .alertSecondButtonReturn: return true
        default: return false
        }
    }

    static func exportSegments(_ segments: [TranscriptSegment]) {
        let consent = NSAlert()
        consent.messageText = L("live59.export.title")
        consent.informativeText = L("live59.export.body")
        consent.addButton(withTitle: L("live59.export.processed"))
        consent.addButton(withTitle: L("live59.export.raw"))
        consent.addButton(withTitle: L("cancel"))
        let response = consent.runModal()
        guard response == .alertFirstButtonReturn || response == .alertSecondButtonReturn else { return }
        let includeRaw = response == .alertSecondButtonReturn
        do { _ = save(try exportData(segments, includeRaw: includeRaw), name: "Transcript.json") }
        catch { NSAlert(error: error).runModal() }
    }

    static func exportData(_ segments: [TranscriptSegment], includeRaw: Bool) throws -> Data {
        let rows = segments.map { segment in
            LiveTranscriptExportSegment(source: segment.track.sourceTag, streamID: segment.streamID,
                speechStartMs: segment.speechStartMs, lastVoiceMs: segment.lastVoiceMs,
                speakerID: segment.speakerID, endReason: segment.endReason,
                text: segment.text, rawText: includeRaw ? segment.rawText : nil)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(LiveTranscriptExport(version: 1, segments: rows))
    }

    @discardableResult
    private static func save(_ data: Data, name: String) -> Bool {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        do { try data.write(to: url, options: .atomic); return true }
        catch { NSAlert(error: error).runModal(); return false }
    }
}

private struct LiveTranscriptExport: Encodable {
    let version: Int
    let segments: [LiveTranscriptExportSegment]
}
private struct LiveTranscriptExportSegment: Encodable {
    let source: String
    let streamID: String?
    let speechStartMs: UInt64?
    let lastVoiceMs: UInt64?
    let speakerID: String?
    let endReason: String?
    let text: String
    let rawText: String?
    enum CodingKeys: String, CodingKey {
        case source, text
        case streamID = "stream_id", speechStartMs = "speech_start_ms", lastVoiceMs = "last_voice_ms"
        case speakerID = "speaker_id", endReason = "end_reason", rawText = "raw_text"
    }
}
#endif
