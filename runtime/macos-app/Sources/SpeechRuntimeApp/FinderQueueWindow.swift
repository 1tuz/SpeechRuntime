#if os(macOS)
import AppKit
import SwiftUI

@MainActor
final class FinderQueueWindowController {
    static let shared = FinderQueueWindowController()
    private var window: NSWindow?

    func show(queue: FinderTranscriptionQueue) {
        if window == nil {
            let content = FinderQueueView(queue: queue)
            let host = NSHostingController(rootView: content)
            window = NSWindow(contentViewController: host)
            window?.title = L("finder.window.title")
            window?.setContentSize(NSSize(width: 500, height: 450))
            window?.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window?.isReleasedWhenClosed = false
        } else {
            window?.contentViewController = NSHostingController(rootView: FinderQueueView(queue: queue))
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

private struct FinderQueueView: View {
    @ObservedObject var queue: FinderTranscriptionQueue
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L("finder.window.title")).font(.headline)
                Spacer()
                Button(L("finder.clear")) { queue.clearFinished() }
                    .disabled(!queue.jobs.contains { [.complete, .completeWithWarning, .failed, .cancelled].contains($0.state) })
            }
            if let error = queue.submissionError {
                VStack(alignment: .leading, spacing: 8) {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    if queue.submissionNeedsAccessHelp {
                        HStack {
                            Button(L("finder.access.openSettings")) { openFileAccessSettings() }
                            Text(L("finder.access.retry" )).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(10)
                .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
            Toggle(L("finder.normalize.title"), isOn: $queue.normalizeWithDictionary)
                .disabled(queue.isRunning)
            TextField(L("finder.profiles.label"), text: $queue.profileText)
                .textFieldStyle(.roundedBorder)
                .disabled(!queue.normalizeWithDictionary || queue.isRunning)
            Text(L("finder.profiles.help")).font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button(L("finder.start")) { queue.startQueued() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(queue.queuedCount == 0 || queue.isRunning)
            }
            if queue.jobs.isEmpty {
                ContentUnavailableView(L("finder.empty.title"), systemImage: "waveform", description: Text(L("finder.empty.body")))
            } else {
                List(queue.jobs) { job in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: symbol(for: job.state)).frame(width: 20).padding(.top, 2)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(job.source.lastPathComponent).lineLimit(1)
                            if [.decoding, .transcribing, .normalizing].contains(job.state) {
                                ProgressView(value: job.progress)
                                Text(stateText(job.state))
                                    .font(.caption).foregroundStyle(.secondary)
                            } else if !job.detail.isEmpty {
                                Text(job.detail).font(.caption)
                                    .foregroundStyle(job.state == .failed ? .red : (job.state == .completeWithWarning ? .orange : .secondary))
                                    .lineLimit(4)
                                if job.needsAccessHelp {
                                    Button(L("finder.access.openSettings")) { openFileAccessSettings() }
                                        .font(.caption)
                                    Text(L("finder.access.retry")).font(.caption2).foregroundStyle(.secondary)
                                }
                            } else {
                                Text(stateText(job.state)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if job.state == .queued || job.state == .decoding || job.state == .transcribing || job.state == .normalizing {
                            Button(L("cancel")) { queue.cancel(job.id) }.buttonStyle(.borderless)
                        }
                    }.padding(.vertical, 3)
                }.listStyle(.plain)
            }
            Text(L("finder.window.note")).font(.caption2).foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(minWidth: 430, minHeight: 300)
    }

    private func symbol(for state: FinderJob.State) -> String {
        switch state {
        case .queued: "clock"
        case .decoding, .transcribing, .normalizing: "waveform"
        case .complete: "checkmark.circle.fill"
        case .completeWithWarning: "exclamationmark.triangle.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .cancelled: "xmark.circle"
        }
    }
    private func stateText(_ state: FinderJob.State) -> String {
        switch state {
        case .queued: L("finder.state.queued")
        case .decoding: L("finder.state.decoding")
        case .transcribing: L("finder.state.transcribing")
        case .normalizing: L("finder.state.normalizing")
        case .complete: L("finder.state.complete")
        case .completeWithWarning: L("finder.state.warning")
        case .failed: L("finder.state.failed")
        case .cancelled: L("finder.state.cancelled")
        }
    }
}

@MainActor
private func openFileAccessSettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
        NSWorkspace.shared.open(url)
    }
}
#endif
