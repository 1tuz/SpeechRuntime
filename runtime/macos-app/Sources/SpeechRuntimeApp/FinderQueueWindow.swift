#if os(macOS)
import AppKit
import Combine
import SwiftUI

/// Pure layout math behind the floating transcription pill: the one-line
/// collapsed summary and the capped row split for the expanded card. Internal
/// (not private) so tests cover it without instantiating AppKit windows.
enum FinderPillLayout {
    static let collapsedWidth: CGFloat = 360
    static let collapsedHeight: CGFloat = 68
    static let expandedWidth: CGFloat = 420
    static let expandedHeight: CGFloat = 360
    static let expandedCornerRadius: CGFloat = 26
    /// Cap for the "other files" list; with the row count capped at six the
    /// whole expanded card stays inside its fixed window height.
    static let listMaxHeight: CGFloat = 160

    static let collapsedKey = "finder.pill.collapsed"
    static let serviceOffKey = "finder.pill.serviceOff"
    static let doneKey = "finder.pill.done"
    /// States featured as the large "current file" card; still-queued files
    /// stay in the compact list because nothing is happening to them yet.
    static let currentStates: Set<FinderJob.State> = [.checkingService, .loadingModel, .decoding, .transcribing, .diarizing, .normalizing]

    static func windowSize(expanded: Bool) -> CGSize {
        CGSize(width: expanded ? expandedWidth : collapsedWidth,
               height: expanded ? expandedHeight : collapsedHeight)
    }

    /// The single line shown in the collapsed pill (and the expanded header):
    /// service-off trumps everything, a cleanly drained queue reports its
    /// count, everything else is live "files · percent".
    static func collapsedText(jobs: [FinderJob], readinessError: String?) -> (key: String, count: Int, percent: Double) {
        if readinessError != nil { return (serviceOffKey, jobs.count, 0) }
        let metrics = FinderHUDMetrics.summary(jobs: jobs)
        if !jobs.isEmpty && FinderHUDMetrics.shouldAutoDismiss(jobs: jobs) {
            return (doneKey, metrics.completed, 100)
        }
        return (collapsedKey, jobs.count, metrics.progress * 100)
    }

    /// Localized line for `collapsedText` output; the three keys take
    /// different format arguments, so the mapping lives next to the keys.
    static func displayString(_ info: (key: String, count: Int, percent: Double)) -> String {
        switch info.key {
        case serviceOffKey: return L(serviceOffKey)
        case doneKey: return String(format: L(doneKey), info.count)
        default: return String(format: L(collapsedKey), info.count, info.percent)
        }
    }

    /// Row split for the expanded card: the first in-flight job (or the first
    /// failure when nothing is in flight) becomes the featured card, the rest
    /// is a compact list of at most `limit - 1` rows plus an "and N more"
    /// line once the total exceeds `limit`.
    static func rows(jobs: [FinderJob], limit: Int = 6) -> (current: FinderJob?, others: [FinderJob], hidden: Int) {
        let current = jobs.first { currentStates.contains($0.state) } ?? jobs.first { $0.state == .failed }
        let remaining = jobs.filter { $0.id != current?.id }
        let capacity = remaining.contains { $0.recoveryText != nil } ? remaining.count : (jobs.count > limit ? 4 : limit - (current == nil ? 0 : 1))
        let others = Array(remaining.prefix(max(capacity, 0)))
        return (current, others, remaining.count - others.count)
    }
}

/// Floating transcription pill in the SpeechCast style: a compact capsule
/// centered near the top of the main screen that expands downward into a
/// rounded detail card. Non-activating, always on top, auto-dismissed when
/// everything finished cleanly. One controller for the process; the queue is
/// passed on every service invocation and re-observed when it changes.
private final class FinderPillPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class FinderQueueWindowController: NSObject {
    static let shared = FinderQueueWindowController()
    /// Opens the main Speech Runtime panel (wired from AppMain); used by the
    /// "service is off" error block in the expanded pill.
    var openPanel: (() -> Void)?
    private static let autoDismissDelay: TimeInterval = 8

    private var panel: NSPanel?
    private var hostingController: NSHostingController<FinderPillView>?
    private var jobsSubscription: AnyCancellable?
    private var subscribedQueue: ObjectIdentifier?
    private var dismissTask: Task<Void, Never>?
    /// The close button only hides the HUD; queue updates must not pop the
    /// panel back up until the next service invocation.
    private var userHidden = false
    /// Compact capsule by default; the user's choice survives queue updates
    /// and user hiding, and is reset only when the panel is torn down.
    private var expanded = false
    /// The pill grows downward from a fixed top edge: captured on first
    /// presentation (upper third of the main screen) or refreshed after the
    /// user drags the pill somewhere else.
    private var anchorTopY: CGFloat?
    private var anchorCenterX: CGFloat?
    private var userMoved = false
    /// Suppresses windowDidMove while the controller positions the panel
    /// programmatically, so only real drags re-anchor the pill.
    private var layingOut = false
    /// Set when the pill was hidden to make room for the menu panel; cleared
    /// when the panel closes and the pill is restored (or has nothing to show).
    private var hiddenForPanel = false
    /// The queue observed by the current subscription, for the restore check.
    private weak var observedQueue: FinderTranscriptionQueue?

    func show(queue: FinderTranscriptionQueue) {
        userHidden = false
        // A pending auto-dismiss from the previous queue must not hide the
        // pill while new jobs are already running.
        dismissTask?.cancel(); dismissTask = nil
        let view = FinderPillView(queue: queue,
                                  expanded: expanded,
                                  onToggleExpanded: { [weak self] in self?.toggleExpanded() },
                                  onClose: { [weak self] in self?.hideByUser() },
                                  openPanel: { [weak self] in self?.openPanel?() },
                                  onDragged: { [weak self] in self?.anchorDidMove() })
        if panel == nil {
            let hosting = NSHostingController(rootView: view)
            // layout() drives the window frame from the SwiftUI ideal size so
            // the top edge stays anchored; no automatic window resizing here.
            hosting.sizingOptions = []
            let panel = FinderPillPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 360),
                                styleMask: [.borderless],
                                backing: .buffered, defer: false)
            panel.contentViewController = hosting
            panel.contentMinSize = NSSize(width: 0, height: 0)
            panel.setContentSize(NSSize(width: 460, height: 360))
            panel.center()
            panel.hidesOnDeactivate = false
            // Dragging is handled by the SwiftUI window-drag gesture on the
            // content; AppKit's background dragging would take mouseDown away
            // from the capsule's tap gesture.
            panel.isMovableByWindowBackground = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.isOpaque = false
            panel.backgroundColor = .clear
            // The borderless panel has a rectangular frame. Draw the shadow
            // from the clipped SwiftUI shell so its corners stay rounded.
            panel.hasShadow = false
            panel.isReleasedWhenClosed = false
            panel.delegate = self
            self.panel = panel
            self.hostingController = hosting
            anchorTopY = nil
            anchorCenterX = nil
            userMoved = false
        } else {
            hostingController?.rootView = view
        }
        subscribeIfNeeded(queue)
        // The panel starts with a placeholder frame. Size and position it from
        // the pill's SwiftUI content before showing it; otherwise the first
        // invocation exposes the large centered placeholder window until the
        // user toggles the pill and triggers layout().
        layout()
        present()
    }

    func dismiss() {
        userHidden = false
        dismissTask?.cancel(); dismissTask = nil
        guard let panel else { return }
        self.panel = nil
        hostingController = nil
        expanded = false
        hiddenForPanel = false
        panel.delegate = nil
        panel.orderOut(nil)
        panel.close()
    }

    /// The close button: hide the panel only. Jobs keep running in the
    /// background; cancelling lives in the separate "cancel all" button.
    private func hideByUser() {
        userHidden = true
        dismissTask?.cancel(); dismissTask = nil
        panel?.orderOut(nil)
    }

    /// Hides the panel without marking it user-hidden, so the next service call
    /// shows it again. Used when another window of the app takes the stage.
    func hideFromOutside() {
        dismissTask?.cancel(); dismissTask = nil
        hiddenForPanel = panel?.isVisible == true
        panel?.orderOut(nil)
    }

    /// Brings the pill back after the menu panel closed, but only if it was
    /// hidden for that panel and the queue still has unfinished work. A pill the
    /// user closed with its own button, or a finished queue, stays away.
    func restoreAfterPanel() {
        guard hiddenForPanel, let panel, !panel.isVisible else { return }
        hiddenForPanel = false
        guard let queue = observedQueue, queue.canRetryReadinessFailure || queue.jobs.contains(where: { FinderHUDMetrics.activeStates.contains($0.state) }) else { return }
        present()
    }

    private func present() {
        guard let panel else { return }
        NSApp.activate(ignoringOtherApps: true)
        guard !panel.isVisible else { panel.makeKeyAndOrderFront(nil); return }
        let animate = RuntimeMotion.appKitEnabled
        panel.alphaValue = animate ? 0 : 1
        panel.makeKeyAndOrderFront(nil)
        if animate {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = RuntimeMotion.standard
                panel.animator().alphaValue = 1
            }
        }
    }

    private func toggleExpanded() {
        expanded.toggle()
        // SwiftUI applies the view's expanded state after this action returns.
        // Measuring immediately uses the old content and clips the card.
        DispatchQueue.main.async { [weak self] in self?.layout() }
    }

    /// Rebuilds the window frame from the SwiftUI ideal size: the top edge
    /// stays put so expansion and collapse grow downward, and the horizontal
    /// center follows the main screen until the user drags the pill.
    private func layout() {
        guard let panel else { return }
        // A ScrollView has no useful unbounded ideal height. Fixed panel
        // dimensions keep the window frame aligned with the visible glass shell.
        let size = FinderPillLayout.windowSize(expanded: expanded)
        let visible = NSScreen.main?.visibleFrame ?? panel.frame
        if anchorTopY == nil {
            // Upper third: the collapsed capsule is centered on the 72% line of
            // the visible frame, leaving headroom below the menu bar.
            anchorTopY = visible.minY + visible.height * 0.72 + size.height / 2
        }
        if anchorCenterX == nil || !userMoved {
            anchorCenterX = visible.midX
        }
        let frame = NSRect(x: (anchorCenterX ?? visible.midX) - size.width / 2,
                           y: (anchorTopY ?? visible.maxY) - size.height,
                           width: size.width, height: size.height)
        layingOut = true
        defer { layingOut = false }
        // Window geometry is functional, not a recurring animation. Keep the
        // top anchor and avoid animating layout and AppKit frames simultaneously.
        panel.setFrame(frame, display: true, animate: false)
    }

    private func subscribeIfNeeded(_ queue: FinderTranscriptionQueue) {
        let identifier = ObjectIdentifier(queue)
        guard subscribedQueue != identifier else { return }
        subscribedQueue = identifier
        observedQueue = queue
        jobsSubscription = queue.$jobs
            .receive(on: DispatchQueue.main)
            .sink { @MainActor [weak self, weak queue] jobs in
                guard let queue else { return }
                self?.handleJobsChanged(jobs, queue: queue)
            }
    }

    private func handleJobsChanged(_ jobs: [FinderJob], queue: FinderTranscriptionQueue) {
        guard panel != nil, !userHidden else { return }
        if jobs.isEmpty && queue.submissionError == nil && queue.readinessError == nil {
            dismiss()
            return
        }
        dismissTask?.cancel()
        dismissTask = nil
    }
}

extension FinderQueueWindowController: NSWindowDelegate {
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        hideByUser()
        return false
    }
    /// A real drag re-anchors the pill where the user left it; the frames the
    /// controller sets itself are ignored via `layingOut`.
    func windowDidMove(_ notification: Notification) {
        guard !layingOut, let panel, notification.object as? NSWindow === panel else { return }
        anchorTopY = panel.frame.maxY
        anchorCenterX = panel.frame.midX
        userMoved = true
    }

    /// The SwiftUI window-drag gesture has moved the window: adopt its frame as
    /// the new anchor so layout() does not pull the pill back.
    func anchorDidMove() {
        guard let panel else { return }
        anchorTopY = panel.frame.maxY
        anchorCenterX = panel.frame.midX
        userMoved = true
    }
}

/// The SwiftUI content of the pill: a compact capsule when collapsed, an
/// expanded rounded card with the current file featured large, the compact
/// list of the rest and the same error / done blocks as before.
private struct FinderPillView: View {
    @ObservedObject var queue: FinderTranscriptionQueue
    @State var expanded: Bool
    var onToggleExpanded: () -> Void
    var onClose: () -> Void
    var openPanel: () -> Void
    /// Called after the window-drag gesture moved the pill.
    var onDragged: (() -> Void)?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage("liquidGlassEnabled") private var liquidGlassEnabled = true

    private var hasActiveJobs: Bool {
        queue.jobs.contains { FinderHUDMetrics.activeStates.contains($0.state) }
    }
    private var hasFailedJobs: Bool {
        queue.jobs.contains { $0.state == .failed }
    }
    private var allFinished: Bool {
        !queue.jobs.isEmpty && !hasActiveJobs
    }
    private var stateLine: String {
        if allFinished && hasFailedJobs { return L("finder.hud.doneWithProblems") }
        return FinderPillLayout.displayString(
            FinderPillLayout.collapsedText(jobs: queue.jobs, readinessError: queue.readinessError))
    }
    private var percentValue: String {
        String(format: "%.0f%%",
               min(max(FinderHUDMetrics.summary(jobs: queue.jobs).progress, 0), 1) * 100)
    }

    var body: some View {
        Group {
            if expanded {
                expandedContent
            } else {
                collapsedContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .pillBackground(reduceTransparency: reduceTransparency, expanded: expanded)
        .pillClip(expanded: expanded)
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
        .runtimeMotionScope()
    }

    /// Tells the controller the window was moved by the drag gesture, so the
    /// anchor follows the pill instead of snapping back at the next layout.
    private func didDrag() { onDragged?() }

    // MARK: Collapsed capsule

    private var collapsedContent: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    statusIcon
                    Text(stateLine)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
                .onTapGesture(perform: toggleExpanded)
                Spacer(minLength: 0)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .help(L("finder.hud.close"))
                .accessibilityLabel(L("finder.hud.close"))
            }
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 9))
            progressBar
                .contentShape(Rectangle())
                .onTapGesture(perform: toggleExpanded)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .help(L("finder.pill.expand"))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(stateLine)
        .accessibilityValue(percentValue)
        .accessibilityAction(.default, toggleExpanded)
    }

    private func toggleExpanded() {
        expanded.toggle()
        onToggleExpanded()
    }

    @ViewBuilder
    private var statusIcon: some View {
        if queue.readinessError != nil {
            Image(systemName: "power")
                .font(.system(size: 14))
                .foregroundStyle(Color.orange)
        } else if hasActiveJobs {
            liveWaveformIcon
        } else if hasFailedJobs {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14))
                .foregroundStyle(Color.orange)
        } else if !queue.jobs.isEmpty {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 14))
                .foregroundStyle(Color.green)
        } else {
            Image(systemName: "waveform")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
        }
    }

    private var liveWaveformIcon: some View {
        // Recording/progress state is already conveyed by status and progress.
        // No forever-running pulse, even when decorative motion is enabled.
        Image(systemName: "waveform")
            .font(.system(size: 14))
            .foregroundStyle(Color.accentColor)
    }

    /// Thin progress strip under the state line; the width equals the line.
    private var progressBar: some View {
        let progress = min(max(FinderHUDMetrics.summary(jobs: queue.jobs).progress, 0), 1)
        return GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.12))
                Capsule().fill(Color.accentColor)
                    .frame(width: proxy.size.width * progress)
            }
        }
        .frame(height: 3)
        .accessibilityHidden(true)
    }

    // MARK: Expanded card

    @AppStorage("finder59Timestamps") private var includeTimestamps = false
    @AppStorage("finder59AudioTrack") private var audioTrack = 1

    private var expandedContent: some View {
        let rows = FinderPillLayout.rows(jobs: queue.jobs)
        return VStack(alignment: .leading, spacing: 10) {
            header
            progressBar
            Toggle(L("finder59.timestamps"), isOn: $includeTimestamps).font(.caption)
            Stepper(String(format: L("finder59.trackSelection"), max(1, audioTrack)), value: $audioTrack, in: 1...16).font(.caption)
            Text(L("finder59.trackWarning")).font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let readiness = queue.readinessError {
                        errorBlock(message: readiness, systemImage: "power") {
                            HStack {
                                Button(L("finder.hud.openMenu"), action: openPanel)
                                if queue.canRetryReadinessFailure {
                                    Button(L("finder.hud.retry"), action: queue.retryReadinessFailures)
                                }
                            }
                        }
                    }
                    if let submission = queue.submissionError {
                        errorBlock(message: submission, systemImage: "exclamationmark.triangle.fill") {
                            if queue.submissionNeedsAccessHelp {
                                HStack {
                                    Button(L("finder.access.openSettings"), action: openFileAccessSettings)
                                    Text(L("finder.access.retry")).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    if queue.jobs.isEmpty {
                        Text(L("finder.empty.title")).font(.callout).foregroundStyle(.secondary)
                    } else {
                        if let current = rows.current {
                            currentJobCard(current)
                        }
                        otherJobsList(rows)
                    }
                    if allFinished {
                        doneRow
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: .infinity)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    /// Tapping the state text collapses the pill back to the capsule.
    private var header: some View {
        HStack(spacing: 8) {
            Text(stateLine)
                .font(.headline)
                .lineLimit(1)
            Spacer(minLength: 0)
            Button(action: onClose) {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .help(L("finder.hud.close"))
            .accessibilityLabel(L("finder.hud.close"))
        }
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 9))
    }

    /// The current file featured large: name, its own progress and phase; when
    /// nothing is in flight this block shows the first failure instead.
    private func currentJobCard(_ job: FinderJob) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(job.source.lastPathComponent)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(job.source.lastPathComponent)
            if job.recoveryText != nil && job.state == .failed {
                Button(L("finder59.saveRaw")) { queue.saveRecoveredTranscript(job.id) }
                if job.state == .failed { Button(L("finder59.retryNormalization")) { queue.retryRecoveredTranscript(job.id) } }
                Text(L("finder59.recoveryNotice")).font(.caption).foregroundStyle(.secondary)
            }
            if job.state == .failed {
                if job.detail.isEmpty {
                    Text(L("finder.state.failed")).font(.caption).foregroundStyle(.red)
                } else {
                    Text(job.detail)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView(value: min(max(job.progress, 0), 1))
                        .controlSize(.small)
                        .frame(maxWidth: .infinity)
                    Text(String(format: "%.0f%%", job.progress * 100))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Text(stateText(job.state))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
        .accessibilityValue(String(format: "%.0f%%", job.progress * 100))
    }

    private func otherJobsList(_ rows: (current: FinderJob?, others: [FinderJob], hidden: Int)) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(rows.others) { compactRow($0) }
                if rows.hidden > 0 {
                    Text(String(format: L("finder.pill.more"), rows.hidden))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxHeight: FinderPillLayout.listMaxHeight)
    }

    private func compactRow(_ job: FinderJob) -> some View {
        let active = FinderHUDMetrics.activeStates.contains(job.state)
        return HStack(spacing: 8) {
            Image(systemName: symbol(for: job.state))
                .font(.system(size: 11))
                .foregroundStyle(color(for: job.state))
                .frame(width: 14)
                .accessibilityHidden(true)
            Text(job.source.lastPathComponent)
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 6)
            if job.recoveryText != nil && job.state == .failed {
                Button(L("finder59.saveRaw")) { queue.saveRecoveredTranscript(job.id) }
                if job.state == .failed { Button(L("finder59.retryNormalization")) { queue.retryRecoveredTranscript(job.id) } }
            } else if active {
                Text(String(format: "%.0f%%", job.progress * 100))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else {
                Image(systemName: symbol(for: job.state))
                    .font(.system(size: 11))
                    .foregroundStyle(color(for: job.state))
                    .accessibilityLabel(stateText(job.state))
            }
        }
    }

    private var doneRow: some View {
        HStack {
            let problems = FinderHUDMetrics.hasProblems(jobs: queue.jobs)
            Text(problems ? L("finder.hud.doneWithProblems") : L("finder.hud.done"))
                .font(.callout)
                .foregroundStyle(problems ? Color.orange : Color.secondary)
            Spacer()
            Button(L("finder.clear"), action: queue.clearFinished)
        }
    }

    private func errorBlock(message: String,
                            systemImage: String,
                            @ViewBuilder trailing: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(message, systemImage: systemImage)
                .font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            trailing()
        }
        .padding(10)
        .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func symbol(for state: FinderJob.State) -> String {
        switch state {
        case .queued: "clock"
        case .checkingService: "hourglass"
        case .loadingModel: "cylinder.split.1x2"
        case .decoding, .transcribing, .diarizing, .normalizing: "waveform"
        case .complete: "checkmark.circle.fill"
        case .completeWithWarning: "exclamationmark.triangle.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .cancelled: "xmark.circle"
        }
    }
    private func color(for state: FinderJob.State) -> Color {
        switch state {
        case .complete: .green
        case .completeWithWarning: .orange
        case .failed: .red
        default: .secondary
        }
    }
    private func stateText(_ state: FinderJob.State) -> String {
        switch state {
        case .queued: L("finder.state.queued")
        case .checkingService: L("finder.state.checkingService")
        case .loadingModel: L("finder.state.loadingModel")
        case .decoding: L("finder.state.decoding")
        case .transcribing: L("finder.state.transcribing")
        case .diarizing: L("finder.state.diarizing")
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

private extension View {
    @ViewBuilder
    func pillClip(expanded: Bool) -> some View {
        if expanded {
            self.clipShape(RoundedRectangle(cornerRadius: FinderPillLayout.expandedCornerRadius))
        } else {
            self.clipShape(Capsule())
        }
    }

    /// Mirror of PanelView's nativeGlass for the floating pill: real glass on
    /// current systems, plain material when unavailable or transparency is
    /// reduced. The capsule/rounded shape belongs to the background only, so
    /// the rest of the borderless panel stays fully transparent.
    @ViewBuilder
    func pillBackground(reduceTransparency: Bool, expanded: Bool) -> some View {
        if reduceTransparency {
            if expanded {
                self.background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: FinderPillLayout.expandedCornerRadius))
            } else {
                self.background(Color(nsColor: .windowBackgroundColor), in: Capsule())
            }
        } else {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                self.pillGlass(expanded: expanded)
            } else {
                self.pillMaterial(expanded: expanded)
                    .pillStroke(expanded: expanded)
            }
            #else
            self.pillMaterial(expanded: expanded)
            #endif
        }
    }

    @ViewBuilder
    private func pillMaterial(expanded: Bool) -> some View {
        if expanded {
            self.background(.regularMaterial,
                            in: RoundedRectangle(cornerRadius: FinderPillLayout.expandedCornerRadius))
        } else {
            self.background(.regularMaterial, in: Capsule())
        }
    }

    @ViewBuilder
    @available(macOS 26.0, *)
    private func pillGlass(expanded: Bool) -> some View {
        if expanded {
            self.glassEffect(.regular,
                             in: RoundedRectangle(cornerRadius: FinderPillLayout.expandedCornerRadius))
        } else {
            self.glassEffect(.regular, in: Capsule())
        }
    }

    @ViewBuilder
    private func pillStroke(expanded: Bool) -> some View {
        if expanded {
            self.overlay(RoundedRectangle(cornerRadius: FinderPillLayout.expandedCornerRadius)
                .strokeBorder(Color.primary.opacity(0.08)))
        } else {
            self.overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
        }
    }
}
#endif
