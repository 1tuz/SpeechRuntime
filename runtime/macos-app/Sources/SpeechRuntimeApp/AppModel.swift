#if os(macOS)
import AppKit
import Combine
import Foundation
import ProcessMetrics
import RuntimeUIModel
import ServiceManagement
import UniformTypeIdentifiers

@MainActor
final class AppModel: ObservableObject {
    enum Phase: String { case off, downloading, preparing, starting, idle, loading, ready, listening, processing, stopping, error }
    @Published private(set) var phase: Phase = .off
    @Published private(set) var running = false
    @Published private(set) var busy = false
    @Published private(set) var snapshot: RuntimeSnapshot?
    @Published private(set) var failure: String?
    @Published private(set) var downloadProgress: Double?
    @Published private(set) var parakeetInstalled = false
    @Published private(set) var parakeetArtifactExists = false
    @Published private(set) var gigaamInstalled = false
    @Published private(set) var gigaamArtifactExists = false
    @Published private(set) var selectedASRModelID: String? = AppPaths.selectedModelID
    @Published private(set) var asrBackends: [String: String] = [:]
    @Published private(set) var cpuPercent: Double?
    @Published private(set) var rssBytes: UInt64?
    @Published private(set) var loginEnabled = false
    @Published private(set) var loginNeedsApproval = false
    @Published var settingsVisible = false
    @Published var idleMinutes: Int = UserDefaults.standard.object(forKey: "idleMinutes") as? Int ?? 15
    /// Keep the recognition model resident: the daemon never unloads it for idleness.
    /// Costs memory (hundreds of MiB) and some power while the service is on.
    @Published var keepModelWarm: Bool = UserDefaults.standard.bool(forKey: "keepModelWarm") {
        didSet {
            UserDefaults.standard.set(keepModelWarm, forKey: "keepModelWarm")
            // On-the-fly enable warms the running service right away; disabling
            // never unloads — the plain idle timeout returns at the next start.
            if keepModelWarm, running { startPrewarm() }
        }
    }
    @Published private(set) var prewarming = false
    // Update state: availability banner, install progress, in-flight check.
    @Published private(set) var updateAvailableVersion: String?
    @Published private(set) var updateMessage: String?
    @Published private(set) var updating = false
    @Published private(set) var updateProgress: Double?
    @Published private(set) var checkingUpdates = false
    var autoUpdate: Bool {
        get { UpdateChecker.autoUpdateEnabled }
        set { UpdateChecker.autoUpdateEnabled = newValue }
    }
    let api = RuntimeAPI()
    private let agent = AgentManager()
    private let models = ModelStore()
    private let gigaam = GigaamModelStore()
    let optionalModels = OptionalComponentsStore()
    private var operation: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var prewarmTask: Task<Void, Never>?
    /// Set when the Q8 upgrade finished for a user who had asked for the
    /// service; the task's teardown starts the service right after `busy` clears.
    private var startAfterUpgrade = false
    private var panelVisible = false
    private var rates: [Int32: CPURate] = [:]
    private var desiredEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "serviceEnabled") }
        set { UserDefaults.standard.set(newValue, forKey: "serviceEnabled") }
    }
    var sessions: Int { snapshot?.streams ?? 0 }
    var queue: Int? { snapshot?.selectedModel?.interactive }
    var neuralBytes: UInt64? { snapshot?.worker?.memory?.neural }
    var statusText: String { L("state." + phase.rawValue) }
    var statusSymbol: String {
        if phase == .error { return "exclamationmark.waveform" }
        if !running { return "waveform.slash" }
        return phase == .processing ? "waveform.circle.fill" : "waveform"
    }

    func launch() {
        refreshASRModelState()
        refreshLogin()
        beginMonitoring()
        autoUpdateCheck()
        Task {
            await refresh()
            if desiredEnabled && !running { enable() }
        }
    }

    // MARK: - Updates

    /// Manual check: always notifies, including "you are up to date".
    func checkForUpdates(manual: Bool) {
        guard updateCheckTask == nil else { return }
        if manual { updateMessage = nil; checkingUpdates = true }
        updateCheckTask = Task { [weak self] in
            defer {
                self?.updateCheckTask = nil
                self?.checkingUpdates = false
            }
            do {
                let release = try await UpdateChecker.latestRelease()
                guard let self else { return }
                if UpdateChecker.isTagNewer(release.tag_name, than: UpdateChecker.currentVersion()) {
                    // The actionable banner carries the version; no duplicate text.
                    self.updateAvailableVersion = release.tag_name
                } else if manual {
                    self.updateAvailableVersion = nil
                    self.updateMessage = L("update.latest")
                }
            } catch {
                guard let self, manual else { return }
                self.updateMessage = L("update.error.network")
            }
        }
    }
    private var updateCheckTask: Task<Void, Never>?

    /// Silently checks once at launch when auto-update is on (Settings toggle).
    private func autoUpdateCheck() {
        guard autoUpdate else { return }
        checkForUpdates(manual: false)
    }

    /// Installs the pending update: download + verify + replace, then relaunch.
    func installUpdate() {
        guard !updating, let tag = updateAvailableVersion else { return }
        updating = true
        updateProgress = nil
        updateMessage = nil
        updateTask = Task { [weak self] in
            do {
                let release = try await UpdateChecker.latestRelease()
                guard release.tag_name == tag else { throw AppFailure(L("update.error.network")) }
                try await UpdateChecker.install(from: release) { [weak self] progress in
                    Task { @MainActor in self?.updateProgress = progress }
                }
                guard let self else { return }
                self.updating = false
                self.updateAvailableVersion = nil
                self.relaunchApp()
            } catch {
                guard let self else { return }
                self.updating = false
                self.updateProgress = nil
                self.updateMessage = error.localizedDescription
            }
        }
    }
    private var updateTask: Task<Void, Never>?

    func dismissUpdateMessage() { updateMessage = nil }

    private func relaunchApp() {
        // The helper waits for this process to exit before opening the new
        // copy, so the duplicate-instance guard in AppMain never trips.
        // Quit only if the relaunch was actually scheduled; otherwise the
        // updated app stays running and the error is shown to the user.
        switch UpdateRelaunch.schedule(bundlePath: Bundle.main.bundleURL.path, currentPID: ProcessInfo.processInfo.processIdentifier) {
        case .scheduled:
            monitor?.cancel()
            NSApp.terminate(nil)
        case .failed:
            updateMessage = L("update.error.relaunch")
        }
    }
    func visibilityChanged(_ visible: Bool) {
        panelVisible = visible
        rates.removeAll()
        cpuPercent = nil
        beginMonitoring()
    }
    private func beginMonitoring() {
        monitor?.cancel()
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if !self.busy { await self.refresh() }
                let nanos: UInt64 = self.panelVisible ? 2_000_000_000 : 10_000_000_000
                do { try await Task.sleep(nanoseconds: nanos) } catch { return }
            }
        }
    }
    func refresh() async {
        guard !busy else { return }
        refreshASRModelState()
        refreshLogin()
        let ownedPID = await agent.processID()
        // An install/delete operation can begin while processID() is suspended.
        guard !busy else { return }
        guard let pid = ownedPID else {
            running = false; snapshot = nil; cpuPercent = nil; rssBytes = nil; rates.removeAll()
            if phase != .error { phase = .off }
            return
        }
        do {
            let status = try await api.health()
            guard !busy else { return }
            guard status.memory?.pid == pid else { throw AppFailure(L("error.port")) }
            snapshot = status; running = true
            if !status.hasWorker { phase = .error; failure = L("error.worker"); return }
            failure = nil
            phase = status.processing ? .processing : (sessions > 0 ? .listening : (status.modelLoading ? .loading : (status.modelLoaded ? .ready : .idle)))
            if panelVisible { updateMetrics(status) }
            // Keep-warm: re-prewarm after an idle unload, on the periodic tick.
            if keepModelWarm { startPrewarm() }
        } catch {
            running = true; phase = .error; failure = error.localizedDescription
        }
    }
    private func updateMetrics(_ status: RuntimeSnapshot) {
        let pids = Set([ProcessInfo.processInfo.processIdentifier, status.memory?.pid, status.worker?.pid].compactMap { $0 })
        var sumCPU = 0.0, sumRSS: UInt64 = 0
        var completeCPU = true, completeMemory = true
        let now = ProcessInfo.processInfo.systemUptime
        for pid in pids {
            let sample = sr_sample_process(pid)
            guard sample.available else { completeCPU = false; completeMemory = false; continue }
            sumRSS += sample.resident_bytes
            var rate = rates[pid] ?? CPURate()
            if let value = rate.sample(identity: "\(pid)/\(sample.started)", time: now, totalNanos: sample.cpu_ns) {
                sumCPU += value
            } else { completeCPU = false }
            rates[pid] = rate
        }
        rates = rates.filter { pids.contains($0.key) }
        cpuPercent = completeCPU ? sumCPU : nil
        rssBytes = completeMemory ? sumRSS : nil
    }

    func togglePower() {
        if busy { return }
        if running {
            if sessions > 0 || snapshot?.processing == true {
                let alert = NSAlert()
                alert.messageText = L("stop.title")
                alert.informativeText = String(format: L("stop.body"), sessions)
                alert.addButton(withTitle: L("power.off")); alert.addButton(withTitle: L("cancel"))
                guard alert.runModal() == .alertFirstButtonReturn else { return }
            }
            disable()
        } else { enable() }
    }

    // MARK: - ASR model files

    private func refreshASRModelState() {
        let exists = models.isInstalled
        let verified = models.isVerifiedInstalled
        if parakeetArtifactExists != exists { parakeetArtifactExists = exists }
        if parakeetInstalled != verified { parakeetInstalled = verified }
        gigaamArtifactExists = gigaam.isInstalled
        gigaamInstalled = gigaam.isVerifiedInstalled
        selectedASRModelID = AppPaths.selectedModelID
        asrBackends = Dictionary(uniqueKeysWithValues: ASRModelChoice.allCases.map {
            ($0.id, AppPaths.modelBackend($0.id))
        })
    }

    func isInstalled(_ choice: ASRModelChoice) -> Bool {
        choice == .parakeetUltra ? parakeetInstalled : gigaamInstalled
    }

    func hasArtifact(_ choice: ASRModelChoice) -> Bool {
        choice == .parakeetUltra ? parakeetArtifactExists : gigaamArtifactExists
    }

    /// A GigaAM file is on disk but it is not the pinned published Q8 asset.
    var gigaamNeedsQ8Upgrade: Bool {
        gigaam.installedKind != .none && gigaam.installedKind != .publishedQ8
    }

    private func requireStoppedASRService() async throws {
        // Also refuse a manually started daemon on the standard endpoint.
        guard await agent.processID() == nil, (try? await api.health()) == nil else {
            throw AppFailure(L("asr.error.stopFirst"))
        }
        try Task.checkCancellation()
    }

    func downloadASRModel(_ choice: ASRModelChoice) {
        guard !busy, !running else { return }
        busy = true; phase = .downloading; failure = nil; downloadProgress = nil
        operation = Task { [self] in
            defer {
                refreshASRModelState()
                downloadProgress = nil; busy = false; operation = nil
            }
            do {
                try await requireStoppedASRService()
                let progress: @Sendable (Double?) -> Void = { [weak self] progress in
                    Task { @MainActor in
                        guard let self, self.busy, self.phase == .downloading else { return }
                        self.downloadProgress = progress
                    }
                }
                if choice == .parakeetUltra {
                    try await models.ensureInstalled(progress: progress)
                    try Task.checkCancellation()
                    try AppPaths.writeConfiguration(idleSeconds: WarmModelPolicy.idleSeconds(idleMinutes: idleMinutes, keepWarm: keepModelWarm), includeParakeet: true)
                } else {
                    try await gigaam.downloadModel(progress: progress)
                    try Task.checkCancellation()
                    try AppPaths.registerGigaam(idleSeconds: WarmModelPolicy.idleSeconds(idleMinutes: idleMinutes, keepWarm: keepModelWarm))
                }
                // Preparation remains in enable(), as before. No daemon is started.
                phase = .off
            } catch {
                if Task.isCancelled || error is CancellationError { phase = .off }
                else { phase = .error; failure = error.localizedDescription }
            }
        }
    }

    func importGigaamModel() {
        guard !busy, !running else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "gguf") ?? .data]
        panel.message = L("asr.gigaam.importHelp")
        guard panel.runModal() == .OK, let source = panel.url else { return }
        busy = true; phase = .preparing; failure = nil
        operation = Task {
            defer { refreshASRModelState(); busy = false; operation = nil }
            do {
                try await requireStoppedASRService()
                try await gigaam.importModel(from: source)
                try AppPaths.registerGigaam(idleSeconds: WarmModelPolicy.idleSeconds(idleMinutes: idleMinutes, keepWarm: keepModelWarm))
                phase = .off
            } catch {
                if Task.isCancelled || error is CancellationError { phase = .off }
                else { phase = .error; failure = error.localizedDescription }
            }
        }
    }

    /// Replaces a legacy non-Q8 GigaAM install with the published Q8 asset.
    func upgradeGigaamToQ8() {
        guard !busy, !running else { return }
        busy = true; phase = .downloading; failure = nil; downloadProgress = nil
        startAfterUpgrade = false
        operation = Task { [self] in
            defer {
                refreshASRModelState(); busy = false; operation = nil
                // enable() only runs once `busy` is cleared above.
                if startAfterUpgrade { startAfterUpgrade = false; enable() }
            }
            do {
                try await requireStoppedASRService()
                let progress: @Sendable (Double?) -> Void = { [weak self] progress in
                    Task { @MainActor in
                        guard let self, self.busy, self.phase == .downloading else { return }
                        self.downloadProgress = progress
                    }
                }
                try await gigaam.upgradeToPublishedQ8(progress: progress)
                try Task.checkCancellation()
                try AppPaths.registerGigaam(idleSeconds: WarmModelPolicy.idleSeconds(idleMinutes: idleMinutes, keepWarm: keepModelWarm))
                phase = .off
                // The user asked for the service before the update prompt; now
                // that the published Q8 is in place, start what was requested.
                // Deferred past this task's own teardown: `busy` is still set
                // here and enable() refuses to run while it is.
                if UserDefaults.standard.bool(forKey: "serviceEnabled"),
                   AppPaths.selectedModelID == GigaamModelSpec.id { startAfterUpgrade = true }
            } catch {
                if Task.isCancelled || error is CancellationError { phase = .off }
                else { phase = .error; failure = error.localizedDescription }
            }
        }
    }

    func selectASRModel(_ choice: ASRModelChoice) {
        guard !busy, isInstalled(choice) else { return }
        busy = true; failure = nil
        operation = Task {
            defer { refreshASRModelState(); busy = false; operation = nil }
            do {
                if running {
                    try await api.selectModel(choice.id)
                    snapshot = try await api.health()
                } else {
                    try await requireStoppedASRService()
                    if choice == .parakeetUltra {
                        try AppPaths.writeConfiguration(idleSeconds: WarmModelPolicy.idleSeconds(idleMinutes: idleMinutes, keepWarm: keepModelWarm), includeParakeet: true)
                    } else {
                        let entries = (try AppPaths.readConfiguration())["models"] as? [String: Any]
                        if entries?[choice.id] == nil {
                            try AppPaths.registerGigaam(idleSeconds: WarmModelPolicy.idleSeconds(idleMinutes: idleMinutes, keepWarm: keepModelWarm))
                        }
                    }
                    try AppPaths.selectModel(choice.id)
                }
                phase = running ? .idle : .off
            } catch { phase = .error; failure = error.localizedDescription }
        }
    }

    func setASRBackend(_ backend: String, for choice: ASRModelChoice) {
        guard !busy, !running, isInstalled(choice) else { return }
        busy = true; failure = nil
        operation = Task {
            defer { refreshASRModelState(); busy = false; operation = nil }
            do {
                try await requireStoppedASRService()
                if choice == .parakeetUltra {
                    try AppPaths.writeConfiguration(idleSeconds: WarmModelPolicy.idleSeconds(idleMinutes: idleMinutes, keepWarm: keepModelWarm), includeParakeet: true)
                }
                try AppPaths.setBackend(backend, for: choice.id)
            } catch { phase = .error; failure = error.localizedDescription }
        }
    }

    func removeASRModel(_ choice: ASRModelChoice) {
        guard !busy, !running, hasArtifact(choice) else { return }
        busy = true; failure = nil
        operation = Task {
            defer { refreshASRModelState(); busy = false; operation = nil }
            do {
                try await requireStoppedASRService()
                // Removal never selects another model or triggers an automatic
                // reinstall on the next launch.
                desiredEnabled = false
                _ = try AppPaths.readConfiguration()
                if choice == .parakeetUltra { try models.removeInstalled() }
                else { try gigaam.removeInstalled() }
                try AppPaths.unregisterModel(choice.id)
                phase = .off
            } catch {
                if Task.isCancelled || error is CancellationError { phase = .off }
                else { phase = .error; failure = error.localizedDescription }
            }
        }
    }

    func enable() {
        guard !busy else { return }
        busy = true; failure = nil; desiredEnabled = true
        operation = Task {
            do {
                // Refuse to adopt or kill a developer's manually started server on the same port.
                if let existing = try? await api.health() {
                    guard let ownedPID = await agent.processID(), existing.memory?.pid == ownedPID else {
                        throw AppFailure(L("error.port"))
                    }
                }
                guard let selected = AppPaths.selectedModelID else {
                    throw AppFailure(L("asr.error.selectFirst"))
                }
                switch selected {
                case ModelSpec.id:
                    phase = .downloading; downloadProgress = nil
                    try await models.ensureInstalled { [weak self] progress in
                        Task { @MainActor in self?.downloadProgress = progress }
                    }
                    try Task.checkCancellation()
                    if AppPaths.modelBackend(selected) == "ane" {
                        phase = .preparing
                        try await models.prepare()
                    }
                case GigaamModelSpec.id:
                    // Only the published Q8 is a verified install. A legacy file
                    // (the earlier F16 export) must be upgraded first — never
                    // swapped under a running service, so enable() points at
                    // the in-place upgrade instead of starting.
                    if gigaamNeedsQ8Upgrade { throw GigaamUpgradeRequired() }
                    guard gigaam.isVerifiedInstalled else { throw AppFailure(L("asr.unverified")) }
                    if AppPaths.modelBackend(selected) == "ane" {
                        phase = .preparing
                        try await gigaam.prepare()
                    }
                default:
                    throw AppFailure(L("asr.error.selectFirst"))
                }
                try Task.checkCancellation()
                try AppPaths.writeConfiguration(idleSeconds: WarmModelPolicy.idleSeconds(idleMinutes: idleMinutes, keepWarm: keepModelWarm), includeParakeet: models.isVerifiedInstalled)
                phase = .starting
                try await agent.start(idleSeconds: WarmModelPolicy.idleSeconds(idleMinutes: idleMinutes, keepWarm: keepModelWarm))
                // Child readiness is distinct from launchctl bootstrap success.
                var ready = false
                for _ in 0..<40 {
                    try Task.checkCancellation()
                    if let pid = await agent.processID(), let status = try? await api.health(), status.memory?.pid == pid, status.hasWorker {
                        ready = true; break
                    }
                    try await Task.sleep(nanoseconds: 250_000_000)
                }
                guard ready else { throw AppFailure(L("error.ready")) }
                refreshASRModelState()
                // Prewarm without blocking setup completion: a failed warm-up
                // only falls back to the usual load on the first request.
                if selectedASRModelID != nil { startPrewarm() }
                busy = false; operation = nil
                await refresh()
            } catch {
                // The update prompt is not a failed start: the user asked for the
                // service, so keep that wish and let it start once the model is
                // replaced, instead of silently dropping the preference.
                if !(error is GigaamUpgradeRequired) { desiredEnabled = false }
                refreshASRModelState()
                busy = false; operation = nil
                if Task.isCancelled || error is CancellationError { phase = .off }
                else { phase = .error; failure = error.localizedDescription }
                running = await agent.processID() != nil
            }
        }
    }
    func cancelSetup() {
        operation?.cancel()
        prewarmTask?.cancel()
        prewarmTask = nil
        prewarming = false
        desiredEnabled = false
        // The cancellation handler owns and terminates only the preparation helper.
    }
    func disable() {
        guard !busy else { return }
        prewarmTask?.cancel()
        prewarmTask = nil
        prewarming = false
        busy = true; phase = .stopping; desiredEnabled = false
        operation = Task {
            do {
                let owned = [snapshot?.memory?.pid, snapshot?.worker?.pid].compactMap { $0 }.map {
                    (pid: $0, start: sr_sample_process($0).started)
                }
                try await agent.stop()
                var allExited = owned.isEmpty
                for _ in 0..<50 {
                    allExited = owned.allSatisfy {
                        let sample = sr_sample_process($0.pid)
                        return !sample.available || sample.started != $0.start
                    }
                    if allExited { break }
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                guard allExited else { throw AppFailure(L("error.stop")) }
                snapshot = nil; running = false; phase = .off
                cpuPercent = nil; rssBytes = nil; failure = nil; rates.removeAll()
            } catch { phase = .error; failure = error.localizedDescription }
            busy = false; operation = nil
        }
    }

    // MARK: - Model prewarm

    /// Starts one fire-and-forget warm-up; never duplicates an in-flight one.
    /// Skipped when the model is already loaded, already loading, or a request
    /// is being served — prewarming never competes with real work.
    private func startPrewarm() {
        guard prewarmTask == nil, let id = selectedASRModelID else { return }
        let entry = snapshot?.worker?.models?.first { $0.model == id }
        guard WarmModelPolicy.needsPrewarm(loaded: entry?.loaded ?? false,
                                           loading: entry?.loading ?? false,
                                           inflight: entry?.inflight ?? 0) else { return }
        prewarming = true
        prewarmTask = Task { [weak self] in
            await self?.prewarmSelectedModel(id)
        }
    }
    /// A failed warm-up is not a service failure: the model still loads on the
    /// first request, exactly as it would without prewarming.
    private func prewarmSelectedModel(_ id: String) async {
        defer { prewarming = false; prewarmTask = nil }
        try? await api.loadModel(id, backend: AppPaths.modelBackend(id))
    }
    func setLogin(_ value: Bool) {
        do {
            if value { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            refreshLogin()
        } catch { failure = error.localizedDescription; refreshLogin() }
    }
    func refreshLogin() {
        loginEnabled = SMAppService.mainApp.status == .enabled
        loginNeedsApproval = SMAppService.mainApp.status == .requiresApproval
    }
    func openLoginSettings() { SMAppService.openSystemSettingsLoginItems() }
    func saveIdlePreference() {
        idleMinutes = [5, 15, 30, 60].contains(idleMinutes) ? idleMinutes : 15
        UserDefaults.standard.set(idleMinutes, forKey: "idleMinutes")
        // Applies at next service start; no silent interruption of current sessions.
    }
    func showLog() {
        if FileManager.default.fileExists(atPath: AppPaths.log.path) { NSWorkspace.shared.open(AppPaths.log) }
        else { NSWorkspace.shared.open(AppPaths.support) }
    }
    func revealFiles() { NSWorkspace.shared.open(AppPaths.support) }
    func quitUI() {
        if busy { cancelSetup() }
        monitor?.cancel()
        NSApp.terminate(nil)
    }
}

/// The selected GigaAM file is not the published Q8 asset; the service must not
/// start on it, but the user's "service on" wish is kept across the prompt.
struct GigaamUpgradeRequired: LocalizedError {
    var errorDescription: String? { L("asr.gigaam.update.required") }
}

/// Pure keep-warm decision math, tested without a daemon.
enum WarmModelPolicy {
    /// "Practically never": the daemon only takes an idle-unload timeout in
    /// seconds, so keep-warm is an oversized timeout instead of a new flag.
    static let keepWarmIdleSeconds = 10 * 365 * 24 * 3600

    static func idleSeconds(idleMinutes: Int, keepWarm: Bool) -> Int {
        keepWarm ? keepWarmIdleSeconds : idleMinutes * 60
    }

    static func needsPrewarm(loaded: Bool, loading: Bool, inflight: Int) -> Bool {
        !loaded && !loading && inflight == 0
    }
}
#endif
