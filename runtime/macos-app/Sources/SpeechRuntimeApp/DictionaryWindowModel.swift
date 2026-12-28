#if os(macOS)
import AppKit
import Combine
import Darwin
import Foundation
import SpeechTextTools

/// Owns an editable document, never a second dictionary store. Window edits stay
/// in memory until Save; external writes are compared with the bytes we loaded.
@MainActor
final class DictionaryWindowModel: ObservableObject {
    @Published private(set) var draft = DictionaryDocument()
    @Published private(set) var loaded = false
    @Published private(set) var loading = false
    @Published private(set) var saving = false
    @Published private(set) var attemptedSave = false
    @Published private(set) var externalChange = false
    @Published private(set) var externalNoticeDismissed = false
    @Published private(set) var fileWarning: String?
    @Published var errorMessage: String?
    @Published var query = ""
    @Published var selectedID: String? { didSet { schedulePreview() } }
    @Published var previewInput = "Установи Хельм в Губернетис" {
        didSet { schedulePreview() }
    }
    @Published var previewRepairs = false { didSet { schedulePreview() } }
    @Published private(set) var previewOutput = ""
    @Published private(set) var previewSuggestions: [DictionaryPreviewSuggestion] = []
    @Published private(set) var previewSuggestionCount = 0
    @Published private(set) var previewWarnings: [String] = []
    @Published private(set) var previewError: String?
    @Published private(set) var previewBusy = false
    /// Advisory findings about the sanitized draft, recomputed with the preview.
    @Published private(set) var lintIssues: [DictionaryIssue] = []
    @Published var lintDismissed = false

    let store: DictionaryStore
    var fileURL: URL { store.url }
    var isBusy: Bool { loading || saving }
    var isDirty: Bool { loaded && draft != baseline }
    var canEdit: Bool { loaded && !isBusy }
    var selectedEntry: DictionaryEntry? { draft.entries.first { $0.id == selectedID } }
    var visibleEntries: [DictionaryEntry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return draft.entries }
        return draft.entries.filter {
            ([$0.canonical] + $0.aliases).contains {
                $0.localizedCaseInsensitiveContains(needle)
            }
        }
    }

    private(set) var baseline = DictionaryDocument()
    private var sourceData: Data?
    private var active = false
    private var editGeneration = 0
    private var readGeneration = 0
    private var previewGeneration = 0
    private var reloadAfterSave = false
    private var watcher: DictionaryDirectoryWatcher?
    private var loadTask: Task<Void, Never>?
    private var reloadTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private let previewProcessor = DictionaryPreviewProcessor()

    init(store: DictionaryStore = DictionaryStore()) { self.store = store }

    func activate() {
        guard !active else { return }
        active = true
        loadTask = Task { [weak self] in
            await self?.reload()
            guard let self, self.active else { return }
            self.startWatching()
            self.schedulePreview()
        }
    }

    func deactivate() {
        active = false
        readGeneration += 1
        previewGeneration += 1
        loadTask?.cancel(); loadTask = nil
        reloadTask?.cancel(); reloadTask = nil
        previewTask?.cancel(); previewTask = nil
        watcher?.stop(); watcher = nil
        loading = false
        previewBusy = false
    }

    func updateEntry<Value>(_ id: String, _ keyPath: WritableKeyPath<DictionaryEntry, Value>, to value: Value) {
        guard canEdit, let index = draft.entries.firstIndex(where: { $0.id == id }) else { return }
        draft.entries[index][keyPath: keyPath] = value
        edited()
    }

    func addEntry() {
        guard canEdit else { return }
        let entry = DictionaryEntry(id: UUID().uuidString, canonical: "", aliases: [])
        draft.entries.append(entry)
        query = ""
        selectedID = entry.id
        edited()
    }

    func removeEntry(_ id: String) {
        guard canEdit, let index = draft.entries.firstIndex(where: { $0.id == id }) else { return }
        draft.entries.remove(at: index)
        if selectedID == id { selectedID = draft.entries.isEmpty ? nil : draft.entries[min(index, draft.entries.count - 1)].id }
        edited()
    }

    /// Only a reviewed spelling proposal can become an alias. Speech repairs
    /// have no entryID and must never train the persistent dictionary.
    func addVariant(_ proposal: DictionaryPreviewSuggestion) {
        guard canEdit, proposal.generation == previewGeneration, let id = proposal.entryID,
              let index = draft.entries.firstIndex(where: { $0.id == id }),
              draft.entries[index].canonical == proposal.replacement else { return }
        let alias = proposal.observed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !alias.isEmpty, !draft.entries[index].aliases.contains(where: {
            $0.compare(alias, options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX")) == .orderedSame
        }) else { return }
        draft.entries[index].aliases.append(alias)
        selectedID = id
        edited()
    }

    func keepDraft() { externalNoticeDismissed = true }

    /// One-click fixes for lint findings; both only edit the draft.
    func applySpelling(_ id: String, _ spelling: String) {
        updateEntry(id, \.canonical, to: spelling)
    }

    func addAlias(_ id: String, _ alias: String) {
        guard canEdit, let index = draft.entries.firstIndex(where: { $0.id == id }),
              !draft.entries[index].aliases.contains(where: {
                  $0.compare(alias, options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX")) == .orderedSame
              }) else { return }
        draft.entries[index].aliases.append(alias)
        edited()
    }

    func lintText(_ issue: DictionaryIssue) -> String {
        let t = issue.terms
        switch issue.code {
        case .nearDuplicateCanonical: return String(format: L("dictionary.lint.nearDuplicateCanonical"), t[0], t[1])
        case .unusualSpelling: return String(format: L("dictionary.lint.unusualSpelling"), t[0], t[1])
        case .capitalization: return String(format: L("dictionary.lint.capitalization"), t[0], t[1])
        case .unreachableTerm: return String(format: L("dictionary.lint.unreachableTerm"), t[0])
        case .separatorCollision: return String(format: L("dictionary.lint.separatorCollision"), t[0], t[1])
        case .phraseOverlap: return String(format: L("dictionary.lint.phraseOverlap"), t[0], t[1], t[2])
        case .duplicateTerm: return String(format: L("dictionary.lint.duplicateTerm"), t[0], t[1])
        }
    }

    func discardChanges() {
        draft = baseline
        editGeneration += 1
        attemptedSave = false
        errorMessage = nil
        if !draft.entries.contains(where: { $0.id == selectedID }) { selectedID = draft.entries.first?.id }
        schedulePreview()
    }

    func reload(discardDraft: Bool = false) async {
        guard active else { return }
        if saving { reloadAfterSave = true; return }
        if discardDraft { discardChanges() }
        readGeneration += 1
        let generation = readGeneration
        let editsAtStart = editGeneration
        if !loaded || discardDraft { loading = true }
        defer { if generation == readGeneration { loading = false } }
        do {
            let snapshot = try await store.load(createIfMissing: !loaded)
            guard active, !Task.isCancelled, generation == readGeneration else { return }
            if snapshot.warning != nil {
                fileWarning = L("dictionary.warning.file")
                externalChange = loaded
                externalNoticeDismissed = false
                return
            }
            fileWarning = nil
            if isDirty && (!discardDraft || editGeneration != editsAtStart) {
                if snapshot.sourceData != sourceData {
                    externalChange = true
                    externalNoticeDismissed = false
                }
                return
            }
            if loaded && snapshot.sourceData == sourceData && snapshot.document == baseline {
                externalChange = false
                externalNoticeDismissed = false
                errorMessage = nil
                return
            }
            adopt(snapshot)
            errorMessage = nil
        } catch {
            guard active, !Task.isCancelled, generation == readGeneration else { return }
            errorMessage = message(for: error)
        }
    }

    @discardableResult
    func save() async -> Bool {
        guard loaded, !isBusy else { return false }
        attemptedSave = true
        let candidate = sanitizedDraft
        do { try candidate.validate() } catch {
            errorMessage = message(for: error)
            return false
        }
        saving = true
        readGeneration += 1 // a slow read may not restore a pre-save snapshot
        let editsAtStart = editGeneration
        let expected = sourceData
        errorMessage = nil
        var succeeded = false
        do {
            let snapshot = try await store.save(candidate, expected: expected)
            baseline = snapshot.document
            sourceData = snapshot.sourceData
            if editGeneration == editsAtStart { draft = snapshot.document }
            externalChange = false
            externalNoticeDismissed = false
            fileWarning = nil
            succeeded = true
            attemptedSave = false
            schedulePreview()
        } catch {
            errorMessage = message(for: error)
            if case DictionaryError.changed = error {
                externalChange = true
                externalNoticeDismissed = false
            }
        }
        saving = false
        if reloadAfterSave {
            reloadAfterSave = false
            await reload()
        }
        return succeeded
    }

    func openFile() {
        if !NSWorkspace.shared.open(fileURL) { errorMessage = L("dictionary.error.open") }
    }

    private func adopt(_ snapshot: DictionarySnapshot) {
        baseline = snapshot.document
        draft = snapshot.document
        sourceData = snapshot.sourceData
        loaded = true
        externalChange = false
        externalNoticeDismissed = false
        if !draft.entries.contains(where: { $0.id == selectedID }) { selectedID = draft.entries.first?.id }
        schedulePreview()
    }

    private var sanitizedDraft: DictionaryDocument {
        var value = draft
        for index in value.entries.indices {
            value.entries[index].canonical = value.entries[index].canonical.trimmingCharacters(in: .whitespacesAndNewlines)
            value.entries[index].aliases = value.entries[index].aliases
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        return value
    }

    private func edited() {
        editGeneration += 1
        errorMessage = nil
        lintDismissed = false
        schedulePreview()
    }

    private func schedulePreview() {
        previewGeneration += 1
        let generation = previewGeneration
        previewTask?.cancel()
        previewSuggestions = []
        previewSuggestionCount = 0
        previewWarnings = []
        guard active, loaded else { return }
        guard previewInput.count <= 4000 else {
            previewBusy = false
            previewOutput = ""
            previewError = L("dictionary.preview.limit")
            return
        }
        let text = previewInput
        let document = sanitizedDraft
        let repairs = previewRepairs
        // A newly added blank row is an unfinished form, not a file error.
        guard !document.entries.contains(where: { $0.canonical.isEmpty }) else {
            previewBusy = false
            previewOutput = ""
            previewError = nil
            return
        }
        previewBusy = true
        previewError = nil
        previewTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 200_000_000)
                guard let self, self.active else { return }
                let output = try await self.previewProcessor.normalize(text, document: document, repairs: repairs)
                guard !Task.isCancelled, self.active, generation == self.previewGeneration else { return }
                self.previewOutput = output.result.text
                self.previewSuggestionCount = output.result.suggestions.count
                self.previewSuggestions = output.result.suggestions.prefix(4).map { DictionaryPreviewSuggestion($0, generation: generation) }
                self.lintIssues = output.lint
                self.previewWarnings = output.result.warnings.map { warning in
                    if warning.hasPrefix("Similarity suggestions skipped:") { return L("dictionary.preview.warning.limit") }
                    if warning == "Similarity proposals capped at 64." { return L("dictionary.preview.warning.similarCap") }
                    if warning == "Repair proposals capped at 64." { return L("dictionary.preview.warning.repairCap") }
                    return L("dictionary.preview.warning.generic")
                }
                self.previewBusy = false
            } catch is CancellationError {
                // A newer edit owns the preview; it will publish its own state.
            } catch {
                guard let self, !Task.isCancelled, self.active, generation == self.previewGeneration else { return }
                self.previewOutput = ""
                self.previewWarnings = []
                self.previewError = self.message(for: error)
                self.previewBusy = false
            }
        }
    }

    private func startWatching() {
        guard active else { return }
        watcher?.stop()
        watcher = DictionaryDirectoryWatcher(directory: fileURL.deletingLastPathComponent()) { [weak self] in
            Task { @MainActor [weak self] in self?.fileDidChange() }
        }
        if watcher == nil { fileWarning = L("dictionary.warning.watch") }
    }

    private func fileDidChange() {
        guard active else { return }
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 250_000_000) } catch { return }
            await self?.reload()
        }
    }

    private func message(for error: Error) -> String {
        switch error {
        case DictionaryError.changed: return L("dictionary.error.changed")
        case DictionaryError.unsafeFile: return L("dictionary.error.unsafeFile")
        case DictionaryError.tooLarge: return L("dictionary.error.tooLarge")
        case DictionaryError.invalid(let detail):
            // The library names the two conflicting terms in its English detail.
            if detail.hasPrefix(Self.conflictPrefix) {
                return L("dictionary.error.conflict") + " " + detail.dropFirst(Self.conflictPrefix.count)
            }
            return L("dictionary.error.invalid") + " " + detail
        default: return error.localizedDescription
        }
    }

    private static let conflictPrefix = "conflicting terms across dictionary entries"
}

struct DictionaryPreviewSuggestion: Identifiable {
    let id: String
    let confirmation: Bool
    let observed: String
    let replacement: String
    let entryID: String?
    let generation: Int

    init(_ value: TextSuggestion, generation: Int) {
        id = "\(value.start):\(value.length):\(value.entryID ?? "repair"):\(value.replacement)"
        confirmation = value.reason == "dictionary confirmation"
        observed = value.observed
        replacement = value.replacement
        entryID = value.entryID
        self.generation = generation
    }
}

/// Preview computation is serialized off the UI actor. Superseded tasks exit
/// before normalization and cannot overwrite a newer draft's result.
private actor DictionaryPreviewProcessor {
    func normalize(_ text: String, document: DictionaryDocument, repairs: Bool) throws -> (result: NormalizationResult, lint: [DictionaryIssue]) {
        try Task.checkCancellation()
        let lint = DictionaryLint.issues(in: document)
        return (try TranscriptNormalizer.normalize(text, document: document, cleanup: true,
                                                    suggestSimilar: true, suggestRepairs: repairs), lint)
    }
}

/// Watch the directory, not the file inode: external editors commonly save by
/// atomic rename. The descriptor is closed only by the cancellation handler.
private final class DictionaryDirectoryWatcher: @unchecked Sendable {
    private let source: DispatchSourceFileSystemObject

    init?(directory: URL, changed: @escaping @Sendable () -> Void) {
        let descriptor = open(directory.path, O_EVTONLY)
        guard descriptor >= 0 else { return nil }
        source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete], queue: DispatchQueue(label: "SpeechRuntime.dictionary-watch"))
        source.setEventHandler(handler: changed)
        source.setCancelHandler { _ = close(descriptor) }
        source.resume()
    }

    func stop() { source.cancel() }
    deinit { source.cancel() }
}
#endif
