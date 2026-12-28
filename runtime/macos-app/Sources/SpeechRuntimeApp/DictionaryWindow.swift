#if os(macOS)
import AppKit
import SpeechTextTools
import SwiftUI

@MainActor
final class DictionaryWindowController: NSWindowController, NSWindowDelegate {
    static let shared = DictionaryWindowController()
    let model: DictionaryWindowModel
    private var closingAfterDecision = false
    private var decidingClose = false

    init(store: DictionaryStore = DictionaryStore()) {
        let viewModel = DictionaryWindowModel(store: store)
        model = viewModel
        let hosting = NSHostingController(rootView: DictionaryWindowView(model: viewModel).runtimeMotionScope())
        hosting.sizingOptions = []
        let window = NSWindow(contentViewController: hosting)
        window.title = L("dictionary.title")
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.setContentSize(NSSize(width: 860, height: 600))
        window.contentMinSize = NSSize(width: 720, height: 500)
        window.setFrameAutosaveName("SpeechRuntimeDictionary")
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use init(store:)") }

    func show() {
        window?.title = L("dictionary.title")
        model.activate()
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if closingAfterDecision { closingAfterDecision = false; return true }
        // A previous prompt that never returned (SwiftUI sheet/alert on glass)
        // used to lock the window forever. The second close discards and exits.
        if decidingClose {
            decidingClose = false
            model.discardChanges()
            return true
        }
        guard !model.saving else { return false }
        guard model.isDirty else { return true }
        decidingClose = true
        let response = DictionaryPrompt.closeUnsaved()
        decidingClose = false
        switch response {
        case .alertFirstButtonReturn:
            Task { @MainActor in
                if await self.model.save() { self.closeAfterDecision(sender) }
            }
            return false
        case .alertSecondButtonReturn:
            model.discardChanges()
            return true
        default:
            return false
        }
    }

    func windowWillClose(_ notification: Notification) { model.deactivate() }

    /// Called before the updater replaces the running bundle. A dirty
    /// dictionary used to cancel quit after the files were already swapped,
    /// which removed the status item and left the old process running.
    func prepareForUpdate() async -> Bool {
        if let sheet = window?.attachedSheet {
            window?.endSheet(sheet, returnCode: .cancel)
        }
        decidingClose = false
        guard !model.saving else { return false }
        guard model.isDirty else { return true }
        switch DictionaryPrompt.closeUnsaved() {
        case .alertFirstButtonReturn:
            return await model.save()
        case .alertSecondButtonReturn:
            model.discardChanges()
            return true
        default:
            return false
        }
    }

    /// AppMain calls this before quitting. Saving remains an explicit operation
    /// in the window, so termination never races an unfinished write.
    func canTerminate() -> Bool {
        guard !model.saving, !decidingClose else { show(); return false }
        guard model.isDirty else { return true }
        let alert = NSAlert()
        alert.messageText = L("dictionary.close.title")
        alert.informativeText = L("dictionary.quit.message")
        alert.addButton(withTitle: L("dictionary.quit.return"))
        alert.addButton(withTitle: L("dictionary.quit.discard"))
        if alert.runModal() == .alertSecondButtonReturn { return true }
        show()
        return false
    }

    private func closeAfterDecision(_ window: NSWindow) {
        closingAfterDecision = true
        window.performClose(nil)
    }
}

/// Application-modal prompts. SwiftUI `.alert` on a transparent glass window
/// draws a dim overlay that never receives clicks, so the dictionary stuck.
private enum DictionaryPrompt {
    static func closeUnsaved() -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("dictionary.close.title")
        alert.informativeText = L("dictionary.close.message")
        alert.addButton(withTitle: L("dictionary.save"))
        alert.addButton(withTitle: L("dictionary.discard"))
        alert.addButton(withTitle: L("cancel"))
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        return alert.runModal()
    }

    static func confirm(title: String, message: String, action: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: L("cancel"))
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        return alert.runModal() == .alertFirstButtonReturn
    }
}

private struct DictionaryWindowView: View {
    @ObservedObject var model: DictionaryWindowModel
    @State private var languageVersion = 0
    @State private var showCommunity = false
    @AppStorage("dictionarySidebarWidth") private var sidebarWidth = 230.0
    @State private var sidebarDragOrigin: Double?

    var body: some View {
        VStack(spacing: 0) {
            header
            notices
            HStack(spacing: 0) {
                sidebar.frame(width: sidebarWidth).frame(maxHeight: .infinity)
                Rectangle()
                    .fill(.clear)
                    .frame(width: 8)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 1)
                        .onChanged { value in
                            if sidebarDragOrigin == nil { sidebarDragOrigin = sidebarWidth }
                            guard let origin = sidebarDragOrigin else { return }
                            sidebarWidth = min(300, max(200, origin + value.translation.width))
                        }
                        .onEnded { _ in sidebarDragOrigin = nil })
                    .accessibilityLabel(L("dictionary.resizeSidebar"))
                    .accessibilityValue(String(format: "%.0f pt", sidebarWidth))
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: sidebarWidth = min(300, sidebarWidth + 10)
                        case .decrement: sidebarWidth = max(200, sidebarWidth - 10)
                        @unknown default: break
                        }
                    }
                    .help(L("dictionary.resizeSidebar"))
                detail.frame(minWidth: 430, maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .runtimeWindowBackground()
        .id(languageVersion)
        .onReceive(NotificationCenter.default.publisher(for: .appLanguageChanged)) { _ in languageVersion += 1 }
    }

    private var header: some View {
        HStack(spacing: 12) {
            RuntimeHeaderIcon(systemName: "text.book.closed")
            VStack(alignment: .leading, spacing: 3) {
                Text(L("dictionary.title")).font(RuntimeTypography.windowTitle)
                Text(L("dictionary.subtitle")).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button { showCommunity.toggle() } label: {
                Label(L("community.title"), systemImage: "person.2")
            }
            .popover(isPresented: $showCommunity, arrowEdge: .bottom) {
                ScrollView { CommunityDictionaryView().padding(16) }
                    .frame(width: 380, height: 410)
            }
            if model.isBusy { ProgressView().controlSize(.small).accessibilityLabel(L("dictionary.loading")) }
        }
        .padding(.horizontal, 20).padding(.vertical, 16)
    }

    private var notices: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error = model.errorMessage {
                notice(error, symbol: "exclamationmark.triangle", color: .red) {
                    Button(L("dictionary.dismiss")) { model.errorMessage = nil }
                }
            }
            if let warning = model.fileWarning {
                notice(warning, symbol: "exclamationmark.triangle", color: .orange) {
                    Button(L("dictionary.openFile"), action: model.openFile)
                }
            } else if model.externalChange && !model.externalNoticeDismissed {
                notice(L("dictionary.external.message"), symbol: "arrow.triangle.2.circlepath", color: .orange) {
                    Button(L("dictionary.external.reload")) { reloadPressed() }
                    Button(L("dictionary.external.keep"), action: model.keepDraft)
                }
            }
            if !lintSummary.isEmpty && !model.lintDismissed {
                notice(lintSummary, symbol: "exclamationmark.triangle", color: .orange) {
                    Button(L("dictionary.dismiss")) { model.lintDismissed = true }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, model.errorMessage != nil || model.fileWarning != nil || (model.externalChange && !model.externalNoticeDismissed)
                         || (!lintSummary.isEmpty && !model.lintDismissed) ? 12 : 0)
    }

    /// Warnings for the whole draft; hints are shown inside the entry editor.
    private var lintSummary: String {
        let ids = Set(model.draft.entries.map(\.id))
        let warnings = model.lintIssues.filter { $0.severity == .warning && !Set($0.entryIDs).isDisjoint(with: ids) }
        guard !warnings.isEmpty else { return "" }
        let shown = warnings.prefix(4).map { model.lintText($0) }
        var lines = [String(format: L("dictionary.lint.title"), warnings.count)] + shown
        if warnings.count > shown.count { lines.append(String(format: L("dictionary.lint.more"), warnings.count - shown.count)) }
        return lines.joined(separator: "\n")
    }

    private func notice<Actions: View>(_ message: String, symbol: String, color: Color, @ViewBuilder actions: () -> Actions) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(message, systemImage: symbol).font(.callout)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            HStack(spacing: 12, content: actions).buttonStyle(.borderless).font(.callout)
        }
        .foregroundStyle(color)
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    private var sidebar: some View {
        VStack(spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField(L("dictionary.search"), text: $model.query).textFieldStyle(.plain)
                    .accessibilityLabel(L("dictionary.search"))
            }
            .padding(RuntimeSpacing.xs).background(RuntimeFill.searchOverlay, in: RoundedRectangle(cornerRadius: RuntimeRadius.field))
            .padding(.horizontal, 12).padding(.top, 12)
            if !model.loaded {
                VStack(spacing: 12) {
                    Image(systemName: "text.book.closed").font(.title2).foregroundStyle(.secondary).accessibilityHidden(true)
                    Text(L(model.loading ? "dictionary.loading" : "dictionary.unavailable")).font(.callout).foregroundStyle(.secondary)
                    if !model.loading { Button(L("dictionary.reload")) { Task { await model.reload() } } }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.visibleEntries.isEmpty {
                VStack(spacing: 8) {
                    Text(L(model.query.isEmpty ? "dictionary.empty" : "dictionary.noMatches"))
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $model.selectedID) {
                    ForEach(model.visibleEntries) { entry in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: entry.enabled ? "textformat.abc" : "pause.circle")
                                .foregroundStyle(entry.enabled ? Color.accentColor : Color.secondary)
                                .frame(width: 20).accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.canonical.isEmpty ? L("dictionary.newTerm") : entry.canonical)
                                    .font(RuntimeTypography.sidebarItem).lineLimit(1)
                                    .help(entry.canonical)
                                if !entry.aliases.isEmpty {
                                    Text(entry.aliases.joined(separator: " · "))
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 5)
                        .tag(entry.id)
                        .accessibilityLabel(entry.canonical.isEmpty ? L("dictionary.newTerm") : entry.canonical)
                        .accessibilityValue(L(entry.enabled ? "dictionary.enabled" : "dictionary.disabled"))
                    }
                }.listStyle(.sidebar).scrollContentBackground(.hidden)
            }
            HStack {
                Button(action: model.addEntry) { Label(L("dictionary.add"), systemImage: "plus") }
                    .keyboardShortcut("n", modifiers: [.command]).disabled(!model.canEdit)
                Spacer()
                Text("\(model.draft.entries.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .accessibilityLabel(String(format: L("dictionary.count"), model.draft.entries.count))
            }.padding(.horizontal, 12).padding(.bottom, 12)
        }
    }

    @ViewBuilder private var detail: some View {
        if let entry = model.selectedEntry, model.visibleEntries.contains(where: { $0.id == entry.id }) {
            DictionaryEntryEditor(model: model, entry: entry,
                                  remove: {
                                      if DictionaryPrompt.confirm(
                                          title: L("dictionary.delete.title"),
                                          message: String(format: L("dictionary.delete.message"), entry.canonical),
                                          action: L("dictionary.delete")
                                      ) { model.removeEntry(entry.id) }
                                  },
                                  addVariant: { proposal in
                                      if DictionaryPrompt.confirm(
                                          title: L("dictionary.preview.confirmTitle"),
                                          message: String(format: L("dictionary.preview.confirmMessage"),
                                                          proposal.observed, proposal.replacement),
                                          action: L("dictionary.preview.confirmVariant")
                                      ) { model.addVariant(proposal) }
                                  })
                .id(entry.id)
        } else if model.selectedEntry != nil {
            ContentUnavailableView(L("dictionary.selection.hidden"), systemImage: "magnifyingglass",
                                   description: Text(L("dictionary.selection.hidden.body")))
        } else {
            ContentUnavailableView(L("dictionary.select.title"), systemImage: "character.book.closed",
                                   description: Text(L("dictionary.select.body")))
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button(action: model.openFile) { Label(L("dictionary.openFile"), systemImage: "doc.text") }
                .help(L("dictionary.openFile.help"))
            Button { reloadPressed() } label: { Image(systemName: "arrow.clockwise") }
                .accessibilityLabel(L("dictionary.reload")).help(L("dictionary.reload"))
                .disabled(model.isBusy)
            Spacer(minLength: 8)
            Text(L(model.isDirty ? "dictionary.unsaved" : "dictionary.saved"))
                .font(.caption).foregroundStyle(.secondary)
            Button(L("dictionary.discard")) { discardPressed() }
                .disabled(!model.isDirty || model.isBusy)
            Button(L("dictionary.save")) { Task { await model.save() } }
                .buttonStyle(.borderedProminent).keyboardShortcut("s", modifiers: [.command])
                .disabled(!model.isDirty || model.isBusy)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private func reloadPressed() {
        if model.isDirty {
            guard DictionaryPrompt.confirm(
                title: L("dictionary.discard.title"),
                message: L("dictionary.discard.message"),
                action: L("dictionary.discard")
            ) else { return }
            Task { await model.reload(discardDraft: true) }
        } else {
            Task { await model.reload() }
        }
    }

    private func discardPressed() {
        guard DictionaryPrompt.confirm(
            title: L("dictionary.discard.title"),
            message: L("dictionary.discard.message"),
            action: L("dictionary.discard")
        ) else { return }
        Task { await model.reload(discardDraft: true) }
    }
}

private struct DictionaryEntryEditor: View {
    @ObservedObject var model: DictionaryWindowModel
    let entry: DictionaryEntry
    let remove: () -> Void
    let addVariant: (DictionaryPreviewSuggestion) -> Void
    @State private var advanced = false
    @FocusState private var canonicalFocused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text(L("dictionary.term")).font(.headline)
                        Spacer()
                        Button(role: .destructive, action: remove) { Image(systemName: "trash") }
                            .buttonStyle(.borderless).accessibilityLabel(L("dictionary.delete"))
                            .help(L("dictionary.delete")).disabled(!model.canEdit)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L("dictionary.canonical")).font(.callout.weight(.medium))
                        TextField("Kubernetes", text: binding(\.canonical)).textFieldStyle(.roundedBorder)
                            .focused($canonicalFocused).accessibilityLabel(L("dictionary.canonical"))
                        Text(L("dictionary.canonical.help")).font(.caption).foregroundStyle(.secondary)
                        if let problem = canonicalProblem {
                            Text(problem).font(.caption).foregroundStyle(.red)
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L("dictionary.aliases")).font(.callout.weight(.medium))
                        TextEditor(text: Binding(get: {
                            model.draft.entries.first { $0.id == entry.id }?.aliases.joined(separator: "\n") ?? ""
                        }, set: { model.updateEntry(entry.id, \.aliases, to: Self.splitAliases($0)) }))
                        .font(.body).scrollContentBackground(.hidden).padding(6).frame(minHeight: 88, maxHeight: 112)
                        .runtimeInputSurface()
                        .accessibilityLabel(L("dictionary.aliases"))
                        Text(L("dictionary.aliases.help")).font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(model.lintIssues.filter { $0.entryIDs.contains(entry.id) }) { issue in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(model.lintText(issue))
                                .font(.caption)
                                .foregroundStyle(issue.severity == .warning ? Color.orange : Color.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if let suggestion = issue.suggestion, !suggestion.isEmpty {
                                switch issue.code {
                                case .unusualSpelling, .capitalization:
                                    Button(String(format: L("dictionary.lint.fixSpelling"), suggestion)) {
                                        model.applySpelling(entry.id, suggestion)
                                    }.controlSize(.small)
                                case .phraseOverlap:
                                    Button(String(format: L("dictionary.lint.addVariant"), suggestion)) {
                                        model.addAlias(entry.id, suggestion)
                                    }.controlSize(.small)
                                default:
                                    EmptyView()
                                }
                            }
                        }
                    }
                    Toggle(L("review59.confirm"), isOn: Binding(
                        get: { entry.reviewOnly == true },
                        set: { model.updateEntry(entry.id, \.reviewOnly, to: $0) }))
                        .toggleStyle(.switch).controlSize(.small)
                    Toggle(L("dictionary.enabled"), isOn: binding(\.enabled))
                        .toggleStyle(.switch).controlSize(.small)
                    DisclosureGroup(L("dictionary.advanced"), isExpanded: $advanced) {
                        VStack(alignment: .leading, spacing: 6) {
                            Toggle(L("dictionary.similar"), isOn: binding(\.suggestSimilar))
                            Text(L("dictionary.similar.help")).font(.caption).foregroundStyle(.secondary)
                        }.padding(.top, 8)
                    }.font(.callout)
                }
                .disabled(!model.canEdit)
                PhraseChecksView(model: model)
                DictionaryPhrasePreview(model: model, addVariant: addVariant)
                Text(L("dictionary.clientNote")).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
        }
        .onChange(of: entry.id) { _, _ in canonicalFocused = entry.canonical.isEmpty }
        .onAppear { canonicalFocused = entry.canonical.isEmpty }
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<DictionaryEntry, Value>) -> Binding<Value> {
        Binding(get: { model.draft.entries.first { $0.id == entry.id }?[keyPath: keyPath] ?? entry[keyPath: keyPath] },
                set: { model.updateEntry(entry.id, keyPath, to: $0) })
    }

    /// One variant per line; a pasted comma or semicolon separates variants too,
    /// because a comma inside a term can never match. Whitespace is left alone so
    /// a space can still be typed inside a multi-word variant.
    private static func splitAliases(_ text: String) -> [String] {
        text.components(separatedBy: CharacterSet(charactersIn: "\n,;")).filter { !$0.isEmpty }
    }

    private var canonicalProblem: String? {
        let value = entry.canonical.trimmingCharacters(in: .whitespacesAndNewlines)
        if model.attemptedSave && value.isEmpty { return L("dictionary.validation.canonical") }
        if value.count > 200 || value.split(whereSeparator: \.isWhitespace).count > 7 {
            return L("dictionary.validation.termLimit")
        }
        return nil
    }
}

private struct DictionaryPhrasePreview: View {
    @ObservedObject var model: DictionaryWindowModel
    let addVariant: (DictionaryPreviewSuggestion) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L("dictionary.preview.title")).font(.headline)
                Spacer()
                if model.previewBusy { ProgressView().controlSize(.mini) }
            }
            TextField(L("dictionary.preview.input"), text: $model.previewInput, axis: .vertical)
                .textFieldStyle(.plain).lineLimit(2...4)
                .padding(RuntimeSpacing.xs)
                .runtimeInputSurface()
                .accessibilityLabel(L("dictionary.preview.input"))
            if let error = model.previewError {
                Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(model.previewOutput.isEmpty ? L("dictionary.preview.empty") : model.previewOutput)
                    .font(.body).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10).runtimeReadoutSurface()
            }
            ForEach(Array(model.previewWarnings.enumerated()), id: \.offset) { item in
                Label(item.element, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Toggle(L("dictionary.preview.repairs"), isOn: $model.previewRepairs).font(.caption)
            if model.previewSuggestionCount > 0 {
                Text(String(format: L("dictionary.preview.suggestions"), model.previewSuggestionCount))
                    .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                ForEach(model.previewSuggestions) { proposal in
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(proposal.observed) → \(proposal.replacement)").font(.callout).textSelection(.enabled)
                            Text(L(proposal.confirmation ? "review59.confirm" : proposal.entryID == nil ? "dictionary.preview.repairNote" : "dictionary.preview.similarNote"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        if proposal.entryID != nil && !proposal.confirmation {
                            Button(L("dictionary.preview.addVariant")) { addVariant(proposal) }
                                .controlSize(.small).disabled(!model.canEdit)
                        }
                    }
                }
            }
        }
        .padding(14)
        .runtimeCardSurface()
    }
}
#endif
