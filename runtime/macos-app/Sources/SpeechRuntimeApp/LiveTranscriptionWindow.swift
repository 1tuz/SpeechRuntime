#if os(macOS)
import AppKit
import SwiftUI

/// A floating transcript window. Closing it also stops microphone capture.
@MainActor
final class LiveTranscriptionWindowController: NSObject, NSWindowDelegate {
    private var panel: LiveTranscriptPanel?
    private var model: LiveTranscriptionModel?

    func show(model: LiveTranscriptionModel, start: @escaping () -> Void) {
        self.model = model
        if let panel {
            panel.makeKeyAndOrderFront(nil)
            return
        }
        let panel = LiveTranscriptPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 360),
                                        styleMask: [.borderless, .resizable], backing: .buffered, defer: false)
        panel.minSize = NSSize(width: 340, height: 240)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // The translucent glass supplies its own depth; a rectangular AppKit
        // window shadow can show as a dark outline around the rounded surface.
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = false
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: LiveTranscriptView(model: model, start: start, close: { [weak self] in
            self?.panel?.close()
        }))
        panel.center()
        self.panel = panel
        panel.makeKeyAndOrderFront(nil)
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

private struct LiveTranscriptView: View {
    @ObservedObject var model: LiveTranscriptionModel
    let start: () -> Void
    let close: () -> Void
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var copied = false
    @State private var copyFeedbackTask: Task<Void, Never>?
    @State private var correctionError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Button(action: close) { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .help(L("live.close")).accessibilityLabel(L("live.close"))
                Text(L("live.title")).font(.headline)
                    .gesture(WindowDragGesture())
                Spacer()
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
                }
                    .buttonStyle(.borderless)
                    .disabled(model.text.isEmpty)
                    .help(L(copied ? "live.copied" : "live.copy"))
                    .accessibilityLabel(L(copied ? "live.copied" : "live.copy"))
            }
            Divider()
            TranscriptTextView(text: model.text, correct: correctSelection)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            if let correctionError {
                Label(correctionError, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let warning = model.warningMessage {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if copied {
                    Text(L("live.copied")).font(.caption).foregroundStyle(.secondary)
                }
                Circle().fill(model.isRecording ? Color.red : Color.secondary).frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(L(model.isStopping ? "live.stopping" : model.isStarting ? "live.starting" : model.isRecording ? "live.recording" : "live.ready"))
                    .font(.caption).foregroundStyle(.secondary)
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
        .liveGlass(reduceTransparency: reduceTransparency)
    }

    private func correctSelection(_ range: NSRange) {
        let snapshot = model.text
        guard let selectedRange = Range(range, in: snapshot) else { return }
        let selected = String(snapshot[selectedRange])
        let dialog = NSAlert()
        dialog.messageText = L("live.correction.title")
        dialog.informativeText = String(format: L("live.correction.prompt"), selected)
        dialog.addButton(withTitle: L("live.correction.save"))
        dialog.addButton(withTitle: L("cancel"))
        let field = NSTextField(string: selected)
        field.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        dialog.accessoryView = field
        guard dialog.runModal() == .alertFirstButtonReturn else { return }
        do {
            let correction = try LiveTranscriptCorrection(text: snapshot, range: range, replacement: field.stringValue)
            correctionError = nil
            Task { @MainActor in
                do {
                    try await correction.save()
                    if !model.applyCorrection(correction) {
                        correctionError = L("live.correction.changed")
                    }
                } catch { correctionError = error.localizedDescription }
            }
        } catch { correctionError = error.localizedDescription }
    }
}

private struct TranscriptTextView: NSViewRepresentable {
    let text: String
    let correct: (NSRange) -> Void

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.contentView.drawsBackground = false
        scroll.hasVerticalScroller = true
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
        scroll.documentView = view
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? CorrectableTextView else { return }
        view.correct = correct
        if view.string != text {
            let selection = view.selectedRange()
            view.string = text
            if NSMaxRange(selection) <= (text as NSString).length { view.setSelectedRange(selection) }
        }
    }
}

private final class CorrectableTextView: NSTextView {
    var correct: ((NSRange) -> Void)?

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        if selectedRange().length > 0 {
            menu.addItem(.separator())
            let item = NSMenuItem(title: L("live.correction.menu"), action: #selector(correctSelectedText), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        return menu
    }

    @objc private func correctSelectedText() { correct?(selectedRange()) }
}

private extension View {
    @ViewBuilder func liveGlass(reduceTransparency: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 22)
        if reduceTransparency {
            self.background(Color(nsColor: .windowBackgroundColor), in: shape)
        } else {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                self.glassEffect(.regular, in: shape)
            } else {
                self.background(.regularMaterial, in: shape)
            }
            #else
            self.background(.regularMaterial, in: shape)
            #endif
        }
    }
}
#endif
