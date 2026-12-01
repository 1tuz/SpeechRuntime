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
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: LiveTranscriptView(model: model, start: start, close: { [weak self] in
            self?.panel?.performClose(nil)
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

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Button(action: close) { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .help(L("live.close")).accessibilityLabel(L("live.close"))
                Text(L("live.title")).font(.headline)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.text, forType: .string)
                } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.borderless)
                    .disabled(model.text.isEmpty)
                    .help(L("live.copy")).accessibilityLabel(L("live.copy"))
            }
            Divider()
            ScrollView {
                Text(model.text.isEmpty ? L("live.empty") : model.text)
                    .foregroundStyle(model.text.isEmpty ? .secondary : .primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            if let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Circle().fill(model.isRecording ? Color.red : Color.secondary).frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(L(model.isStopping ? "live.stopping" : model.isRecording ? "live.recording" : "live.ready"))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(model.isRecording ? L("live.stop") : L("live.start")) {
                    if model.isRecording { model.stop() } else { start() }
                }
                .disabled(model.isStopping)
                .controlSize(.small)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .liveGlass(reduceTransparency: reduceTransparency)
    }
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
