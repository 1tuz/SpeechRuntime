#if os(macOS)
import AppKit
import SpeechRuntimeCore
import SwiftUI

/// The dictation panel's rounded shell; deliberately larger than the shared
/// field/card radii because it is the window edge, not an inset surface.
private let livePanelCornerRadius: CGFloat = 22

/// A floating transcript window. Closing it also stops microphone capture.
@MainActor
final class LiveTranscriptionWindowController: NSObject, NSWindowDelegate {
    private var panel: LiveTranscriptPanel?
    private var model: LiveTranscriptionModel?

    func show(model: LiveTranscriptionModel, start: @escaping () -> Void) {
        self.model = model
        // Re-enumerate inputs on every open: devices can plug or unplug while
        // the panel is closed, and the device picker plus the missing-device
        // caption read this list.
        model.refreshMicrophoneDevices()
        NSApp.activate(ignoringOtherApps: true)
        if let panel {
            panel.makeKeyAndOrderFront(nil)
            panel.orderFrontRegardless()
            return
        }
        let panel = LiveTranscriptPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 360),
                                        styleMask: [.borderless, .resizable], backing: .buffered, defer: false)
        panel.minSize = NSSize(width: 480, height: 240)
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        panel.maxSize = NSSize(width: max(480, visible.width - 32), height: max(240, visible.height - 32))
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // The translucent glass supplies its own depth; a rectangular AppKit
        // window shadow can show as a dark outline around the rounded surface.
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = false
        panel.delegate = self
        let hosting = PanelHostingView(rootView: LiveTranscriptView(model: model, start: start, close: { [weak self] in
            self?.panel?.close()
        }))
        // The text view's ideal height can grow with the transcript; the user,
        // not SwiftUI's intrinsic sizing, controls the panel's dimensions.
        hosting.sizingOptions = []
        hosting.frame = NSRect(origin: .zero, size: panel.frame.size)
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
        panel.center()
        self.panel = panel
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
    }

    func windowWillClose(_ notification: Notification) {
        model?.stop()
        panel = nil
    }
}

private final class LiveTranscriptPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Hosting view for the floating dictation panel. The panel is meant to be
/// driven while another app has focus, so the first click reaches the content
/// instead of only activating the panel.
private final class PanelHostingView: NSHostingView<LiveTranscriptView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct LiveTranscriptView: View {
    @ObservedObject var model: LiveTranscriptionModel
    let start: () -> Void
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("animationsEnabled") private var animationsEnabled = false
    private var motionEnabled: Bool { animationsEnabled && !reduceMotion }
    @State private var copied = false
    @State private var copyFeedbackTask: Task<Void, Never>?
    @State private var correctionError: String?
    @State private var repairSuggestions: [LiveRepairProposal] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Button(action: close) { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .help(L("live.close")).accessibilityLabel(L("live.close"))
                Menu {
                    Button(L("live59.report")) {
                        let dialog = NSAlert()
                        dialog.messageText = L("live59.report")
                        dialog.informativeText = FinalLatency.summary(model.latencySamples, untimed: model.untimedFinals)
                        dialog.runModal()
                    }.disabled(model.latencySamples.isEmpty && model.untimedFinals == 0)
                    Toggle(L("review59.draft"), isOn: $model.previewEnabled)
                        .disabled(model.isRecording || model.isStarting || model.isStopping || model.audioSource != .microphone)
                    Button(L("live59.export.title")) { LiveTranscriptFiles.exportSegments(model.segments) }
                        .disabled(model.segments.isEmpty)
                    if !model.reviewedEdits.isEmpty {
                        Divider()
                        ForEach(model.reviewedEdits) { edit in
                            Button("\(L("live59.undo")): \(edit.from) → \(edit.to)") {
                                if !model.undoEdit(edit.id) { correctionError = L("live.correction.changed") }
                            }
                        }
                    }
                } label: { Image(systemName: "ellipsis.circle") }
                    .help(L("live59.menu"))
                Spacer(minLength: 10)
                    .frame(height: 22)
                    .contentShape(Rectangle())
                    .gesture(WindowDragGesture())
                Button {
                    NSPasteboard.general.clearContents()
                    if NSPasteboard.general.setString(model.text, forType: .string) {
                        copied = true
                        copyFeedbackTask?.cancel()
                        copyFeedbackTask = Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                            guard !Task.isCancelled else { return }
                            copied = false
                        }
                    }
                } label: {
                    Label(L(copied ? "live.copied" : "live.copy"), systemImage: copied ? "checkmark" : "doc.on.doc")
                        .labelStyle(.iconOnly)
                        .contentTransition(motionEnabled ? .opacity : .identity)
                        .animation(motionEnabled ? .easeOut(duration: RuntimeMotion.quick) : nil, value: copied)
                }
                    .buttonStyle(.borderless)
                    .disabled(model.text.isEmpty)
                    .help(L(copied ? "live.copied" : "live.copy"))
                    .accessibilityLabel(L(copied ? "live.copied" : "live.copy"))
                    .contextMenu {
                        Button(L("live.copyRaw")) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(model.rawText, forType: .string)
                        }.disabled(model.rawText.isEmpty)
                    }
            }
            .overlay {
                AudioSourceControl(selection: $model.audioSource)
                    .frame(width: 108, height: 22)
                    .disabled(model.isStarting || model.isStopping || model.sourceSwitchInFlight)
            }
            Divider()
            TranscriptTextView(text: model.text, correct: correctSelection, suggestRepairs: suggestRepairs)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            if let draft = model.draftText {
                Text(L("review59.preview") + " · " + draft).italic().foregroundStyle(.secondary).lineLimit(2)
            }
            if !repairSuggestions.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(repairSuggestions.enumerated()), id: \.offset) { index, proposal in
                        HStack {
                            Text("\(proposal.observed) → \(proposal.replacement)")
                                .lineLimit(1)
                            Spacer()
                            Button(L("live.repair.apply")) { acceptRepair(proposal, index: index) }
                                .controlSize(.small)
                            Button(L("cancel")) { repairSuggestions.remove(at: index) }
                                .controlSize(.small)
                        }
                    }
                }
            }
            if model.missedEvents {
                Label(L("live59.events.missed"), systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
            if correctionError != nil || model.errorMessage != nil || model.warningMessage != nil {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if let correctionError {
                            messageRow(correctionError, color: .red) { self.correctionError = nil }
                        }
                        if let error = model.errorMessage {
                            messageRow(error, color: .red, dismiss: model.dismissErrorMessage)
                        }
                        if let warning = model.warningMessage {
                            messageRow(warning, color: .orange, dismiss: model.dismissWarningMessage)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 70)
            }
            HStack {
                Circle().fill(model.isRecording ? Color.red : Color.secondary).frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(L(model.isStopping ? "live.stopping" : model.isStarting ? model.startupStatusKey : model.isRecording ? "live.recording" : "live.ready"))
                    .font(.caption).foregroundStyle(.secondary)
                if model.isRecording {
                    ProgressView(value: Double(min(1, max(0, model.audioLevel * 4))))
                        .frame(width: 38)
                        .tint(model.capturedAudio ? .accentColor : .secondary)
                        .help(L("live.signal"))
                        .accessibilityLabel(L("live.signal"))
                }
                // The dictionary switch lives in the panel settings; the window only
                // shows whether it is on and what it has done in this session.
                Text(model.dictionaryEnabled
                     ? String(format: L("live.dictionary.replacements"), model.replacementCount)
                     : L("live.dictionary.off"))
                    .font(.caption).foregroundStyle(.secondary)
                    .help(L("live.dictionary.help"))
                if let latency = model.lastFinalLatencyMs {
                    Text(String(format: L("live.latency.last"), latency))
                        .font(.caption).foregroundStyle(.secondary)
                        .help(L("live.latency.help"))
                }
                if model.audioSource == .microphone {
                    Toggle(L("live.smart-turn.toggle"), isOn: $model.smartTurnEnabled)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                        .disabled(model.isRecording || model.isStarting || model.isStopping)
                } else {
                    Toggle(L("live.nemotron.title"), isOn: $model.nemotronEnabled)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                        .disabled(model.isRecording || model.isStarting || model.isStopping)
                }
                Spacer()
                Button(model.isRecording || model.isStarting ? L("live.stop") : L("live.start")) {
                    if model.isRecording || model.isStarting { model.stop() } else { start() }
                }
                .disabled(model.isStopping)
                .controlSize(.small)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .runtimePanelBackground(cornerRadius: livePanelCornerRadius)
        .runtimeMotionScope()
    }

    private func messageRow(_ message: String, color: Color, dismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(color)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(action: dismiss) {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(L("live.dismissMessage"))
            .accessibilityLabel(L("live.dismissMessage"))
        }
    }

    /// Microphone chooser for dictation plus a fixed-height caption strip.
    /// Both caption slots share one reserved line, so a caption appearing or
    /// clearing never resizes the floating panel mid-recording.
    private var microphoneDeviceControls: some View {
        VStack(spacing: 4) {
            Picker(L("live.mic.device.label"), selection: microphoneDeviceSelection) {
                Text(L("live.mic.device.default")).tag(String?.none)
                ForEach(model.microphoneDevices) { device in
                    Text(device.name).tag(Optional(device.id))
                }
            }
            .pickerStyle(.menu)
            .controlSize(.small)
            .disabled(model.isStarting || model.isStopping || model.sourceSwitchInFlight)
            .frame(height: 22)
            deviceCaption
                .font(RuntimeTypography.help)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 16)
        }
    }

    /// A vanished device keeps its stored id while the model captures from the
    /// system default, so the menu shows System Default instead of a dead
    /// entry; picking any option writes through to the persisted selection.
    private var microphoneDeviceSelection: Binding<String?> {
        Binding(get: { model.microphoneDeviceMissing ? nil : model.selectedMicrophoneDeviceID },
                set: { model.selectedMicrophoneDeviceID = $0 })
    }

    @ViewBuilder
    private var deviceCaption: some View {
        if model.microphoneDeviceMissing {
            Text(L("live.mic.device.missing"))
                .foregroundStyle(.orange)
                .help(L("live.mic.device.missing"))
        } else if model.selectedMicrophoneDeviceID != nil, model.micProcessing == .appleVoice {
            Text(L("live.mic-processing.device-note"))
                .foregroundStyle(.secondary)
                .help(L("live.mic-processing.device-note"))
        } else {
            // Reserved blank line; keeps the panel layout height stable.
            Text(verbatim: "")
        }
    }

    private func suggestRepairs(_ range: NSRange) {
        let snapshot = model.text
        guard Range(range, in: snapshot) != nil else { return }
        Task { @MainActor in
            do {
                let client = try RuntimeClient.local()
                let response = try await client.normalizeText(snapshot, cleanup: false, suggestRepairs: true)
                guard response["raw_text"] as? String == snapshot else {
                    throw LiveCaptureError.message("Repair suggestions did not match the current transcript.")
                }
                let proposals = (response["suggestions"] as? [[String: Any]] ?? []).compactMap(LiveRepairProposal.init)
                let matching = proposals.filter { $0.range.location >= range.location && NSMaxRange($0.range) <= NSMaxRange(range) }
                guard !matching.isEmpty else { correctionError = L("live59.suggestions.none"); return }
                correctionError = nil
                repairSuggestions = matching
            } catch { correctionError = error.localizedDescription }
        }
    }

    private func correctSelection(_ range: NSRange) {
        let snapshot = model.text
        guard let selectedRange = Range(range, in: snapshot),
              let anchor = model.correctionAnchor(for: range) else { return }
        let selected = String(snapshot[selectedRange])
        let dialog = NSAlert()
        dialog.messageText = L("live.correction.title")
        dialog.informativeText = String(format: L("live.correction.prompt"), selected)
        dialog.addButton(withTitle: L("live.correction.save"))
        dialog.addButton(withTitle: L("live59.correction.once"))
        dialog.addButton(withTitle: L("cancel"))
        let field = NSTextField(string: selected)
        field.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        let community = CommunityDictionaryService.shared
        let share = NSButton(checkboxWithTitle: L("community.sharePair"), target: nil, action: nil)
        share.state = .off
        if community.sharing {
            let stack = NSStackView(views: [field, share])
            stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
            field.widthAnchor.constraint(greaterThanOrEqualToConstant: 300).isActive = true
            dialog.accessoryView = stack
        } else { dialog.accessoryView = field }
        let response = dialog.runModal()
        guard response == .alertFirstButtonReturn || response == .alertSecondButtonReturn else { return }
        let publishPair = response == .alertFirstButtonReturn && community.sharing && share.state == .on
        do {
            let correction = try LiveTranscriptCorrection(text: snapshot, range: range, replacement: field.stringValue)
            correctionError = nil
            if response == .alertSecondButtonReturn {
                if !model.applyCorrection(correction, anchoredTo: anchor) { correctionError = L("live.correction.changed") }
                return
            }
            Task { @MainActor in
                do {
                    try await correction.save()
                    if !model.applyCorrection(correction, anchoredTo: anchor) {
                        correctionError = L("live.correction.changed")
                    }
                    if publishPair {
                        do { try community.enqueue(source: correction.dictionarySource, target: correction.dictionaryTarget) }
                        catch { correctionError = L("community.error.queue") }
                    }
                } catch { correctionError = error.localizedDescription }
            }
        } catch { correctionError = error.localizedDescription }
    }

    private func acceptRepair(_ proposal: LiveRepairProposal, index: Int) {
        guard model.applyRepair(proposal) else {
            correctionError = L("live.correction.changed")
            repairSuggestions.removeAll()
            return
        }
        repairSuggestions.remove(at: index)
    }
}

/// Source switcher for the floating panel. AppKit resolves the "inactive"
/// appearance variant whenever the panel is not key, which rendered the
/// segments grayed-out while they stayed clickable; the control pins the base
/// appearance so it keeps its active look in every key state. `isEnabled`
/// handling is untouched.
private struct AudioSourceControl: NSViewRepresentable {
    @Binding var selection: AudioSource
    @Environment(\.isEnabled) private var isEnabled
    private let sources: [AudioSource] = [.microphone, .microphoneAndSystem, .system]

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    func makeNSView(context: Context) -> PanelSegmentedControl {
        let control = PanelSegmentedControl()
        control.segmentCount = sources.count
        control.segmentStyle = .rounded
        control.controlSize = .small
        control.trackingMode = .selectOne
        control.segmentDistribution = .fillEqually
        control.setAccessibilityLabel(L("live.source"))
        let mic = NSImage(systemSymbolName: "mic", accessibilityDescription: L("live.source.microphone"))!
        let speaker = NSImage(systemSymbolName: "speaker.wave.2", accessibilityDescription: L("live.source.system"))!
        let both = NSImage(size: NSSize(width: 30, height: 16), flipped: false) { _ in
            mic.draw(in: NSRect(x: 0, y: 1, width: 12, height: 14))
            speaker.draw(in: NSRect(x: 14, y: 1, width: 16, height: 14))
            return true
        }
        both.isTemplate = true
        both.accessibilityDescription = L("live.source.microphoneAndSystem")
        for (index, image) in [mic, both, speaker].enumerated() {
            control.setImage(image, forSegment: index)
            control.setToolTip(L(["live.source.microphone", "live.source.microphoneAndSystem", "live.source.system"][index]), forSegment: index)
        }
        control.target = context.coordinator
        control.action = #selector(Coordinator.changed(_:))
        context.coordinator.trackSystemAppearance(of: control)
        control.pinActiveAppearance()
        return control
    }

    func updateNSView(_ control: PanelSegmentedControl, context: Context) {
        context.coordinator.selection = $selection
        control.isEnabled = isEnabled
        control.pinActiveAppearance()
        control.selectedSegment = sources.firstIndex(of: selection) ?? 0
    }

    static func dismantleNSView(_ control: PanelSegmentedControl, coordinator: Coordinator) {
        coordinator.stopAppearanceTracking()
    }

    final class Coordinator: NSObject {
        var selection: Binding<AudioSource>
        private var appearanceObservation: NSKeyValueObservation?
        init(selection: Binding<AudioSource>) { self.selection = selection }

        /// Re-pin when the system switches between light and dark. Key-state
        /// changes need no refresh: a pinned base appearance renders the active
        /// look whether the panel is key or not. The observation targets
        /// `NSApp` and never retains the control, so there is no retain cycle.
        func trackSystemAppearance(of control: PanelSegmentedControl) {
            guard appearanceObservation == nil else { return }
            appearanceObservation = NSApp.observe(\.effectiveAppearance, options: []) { [weak control] _, _ in
                Task { @MainActor in control?.pinActiveAppearance() }
            }
        }

        func stopAppearanceTracking() {
            appearanceObservation = nil
        }

        @objc func changed(_ sender: NSSegmentedControl) {
            let sources: [AudioSource] = [.microphone, .microphoneAndSystem, .system]
            guard sources.indices.contains(sender.selectedSegment) else { return }
            selection.wrappedValue = sources[sender.selectedSegment]
        }
    }
}

/// NSSegmentedControl for the dictation panel: accepts the first mouse click
/// while the panel is inactive and pins the base aqua/darkAqua appearance
/// derived from the window's effective appearance, so segments render in their
/// active style instead of the inactive-window variant.
private final class PanelSegmentedControl: NSSegmentedControl {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        pinActiveAppearance()
    }

    func pinActiveAppearance() {
        let effective = window?.effectiveAppearance ?? NSApp.effectiveAppearance
        let name = effective.bestMatch(from: [.aqua, .darkAqua]) ?? .aqua
        guard appearance?.name != name else { return }
        appearance = NSAppearance(named: name)
    }
}

private struct TranscriptTextView: NSViewRepresentable {
    let text: String
    let correct: (NSRange) -> Void
    let suggestRepairs: (NSRange) -> Void

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.contentView.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.contentView.postsBoundsChangedNotifications = true
        guard let view = scroll.documentView as? CorrectableTextView else {
            // scrollableTextView creates an NSTextView, so install our subclass.
            let replacement = CorrectableTextView(frame: scroll.contentView.bounds)
            configure(replacement, scroll: scroll)
            return scroll
        }
        configure(view, scroll: scroll)
        return scroll
    }

    private func configure(_ view: CorrectableTextView, scroll: NSScrollView) {
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.font = .systemFont(ofSize: 13)
        view.textColor = .labelColor
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.correct = correct
        view.suggestRepairs = suggestRepairs
        scroll.documentView = view
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? CorrectableTextView else { return }
        context.coordinator.track(scroll)
        view.correct = correct
        view.suggestRepairs = suggestRepairs
        if view.string != text {
            let shouldFollowTranscript = context.coordinator.isFollowingBottom
            let selection = view.selectedRange()
            view.string = text
            if NSMaxRange(selection) <= (text as NSString).length { view.setSelectedRange(selection) }
            context.coordinator.scrollToBottom(of: scroll, if: shouldFollowTranscript)
        }
    }

    func makeCoordinator() -> TranscriptScrollCoordinator { TranscriptScrollCoordinator() }
}

/// Keeps the transcript pinned while the user is reading the newest text.
/// Scrolling away from the bottom pauses following; reaching the bottom again
/// re-enables it.
@MainActor
final class TranscriptScrollCoordinator {
    private(set) var isFollowingBottom = true
    private weak var observedScrollView: NSScrollView?
    private var boundsObserver: NSObjectProtocol?
    private let bottomTolerance: CGFloat = 24
    private var viewportSize: NSSize = .zero
    private var documentSize: NSSize = .zero
    private var isProgrammaticScroll = false
    private var pendingGeometryReanchor = false

    func track(_ scrollView: NSScrollView) {
        guard observedScrollView !== scrollView else { return }
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
        observedScrollView = scrollView
        viewportSize = scrollView.contentView.bounds.size
        documentSize = scrollView.documentView?.bounds.size ?? .zero
        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self, weak scrollView] _ in
            MainActor.assumeIsolated {
                guard let self, let scrollView else { return }
                let newViewportSize = scrollView.contentView.bounds.size
                let newDocumentSize = scrollView.documentView?.bounds.size ?? .zero
                if newViewportSize != self.viewportSize || newDocumentSize != self.documentSize {
                    self.viewportSize = newViewportSize
                    self.documentSize = newDocumentSize
                    // Warnings, window resizing and incoming text move the clip
                    // view without any user scrolling. Preserve the follow state.
                    if self.isFollowingBottom && !self.pendingGeometryReanchor {
                        self.pendingGeometryReanchor = true
                        DispatchQueue.main.async { [weak self, weak scrollView] in
                            guard let self else { return }
                            defer { self.pendingGeometryReanchor = false }
                            guard let scrollView, self.isFollowingBottom else { return }
                            self.scrollToBottom(of: scrollView, if: true)
                        }
                    }
                    return
                }
                guard !self.isProgrammaticScroll && !self.pendingGeometryReanchor else { return }
                self.isFollowingBottom = self.isAtBottom(scrollView)
            }
        }
        isFollowingBottom = isAtBottom(scrollView)
    }

    func scrollToBottom(of scrollView: NSScrollView, if shouldScroll: Bool) {
        guard shouldScroll else { return }
        guard let textView = scrollView.documentView as? NSTextView else { return }
        isProgrammaticScroll = true
        textView.scrollRangeToVisible(NSRange(location: (textView.string as NSString).length, length: 0))
        isFollowingBottom = true
        isProgrammaticScroll = false
    }

    private func isAtBottom(_ scrollView: NSScrollView) -> Bool {
        let visibleMaxY = scrollView.contentView.bounds.maxY
        let documentMaxY = scrollView.documentView?.bounds.maxY ?? visibleMaxY
        return documentMaxY - visibleMaxY <= bottomTolerance
    }

    deinit {
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
    }
}

private final class CorrectableTextView: NSTextView {
    var correct: ((NSRange) -> Void)?
    var suggestRepairs: ((NSRange) -> Void)?

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let standard = super.menu(for: event)
        if selectedRange().length > 0 {
            let copyTitle = standard?.items.first(where: { $0.action == #selector(NSText.copy(_:)) })?.title ?? L("live.copy")
            let copy = NSMenuItem(title: copyTitle, action: #selector(NSText.copy(_:)), keyEquivalent: "")
            copy.target = self
            menu.addItem(copy)
            let repair = NSMenuItem(title: L("live59.suggestions"), action: #selector(suggestSelectedRepairs), keyEquivalent: "")
            repair.target = self
            menu.addItem(repair)
            menu.addItem(.separator())
            let item = NSMenuItem(title: L("live.correction.menu"), action: #selector(correctSelectedText), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        if !string.isEmpty {
            if let standardItem = standard?.items.first(where: { $0.action == #selector(NSText.selectAll(_:)) }),
               let selectAll = standardItem.copy() as? NSMenuItem {
                selectAll.target = self
                menu.addItem(selectAll)
            }
        }
        return menu
    }

    @objc private func correctSelectedText() { correct?(selectedRange()) }
    @objc private func suggestSelectedRepairs() { suggestRepairs?(selectedRange()) }
}
#endif
