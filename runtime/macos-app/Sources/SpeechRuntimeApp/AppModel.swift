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
    /// The model a manual download is running for, so its row can show inline
    /// progress; nil while the enable() path downloads in the background.
    @Published private(set) var downloadingASRChoice: ASRModelChoice?
    @Published private(set) var parakeetInstalled = false
    @Published private(set) var parakeetArtifactExists = false
    @Published private(set) var gigaamInstalled = false
    @Published private(set) var gigaamArtifactExists = false
    @Published private(set) var tinyASRInstalled = false
    @Published private(set) var tinyASRNeedsUpdate = false
    @Published private(set) var tinyASRArtifactExists = false
    @Published private(set) var selectedASRModelID: String? = AppPaths.selectedModelID
    @Published private(set) var asrBackends: [String: String] = [:]
    @Published private(set) var processUsage: RuntimeProcessUsage?
    var cpuPercent: Double? { processUsage?.cpuPercent }
    var rssBytes: UInt64? { processUsage?.rssBytes }
    var footprintBytes: UInt64? { processUsage?.footprintBytes }
    @Published private(set) var loginEnabled = false
    @Published private(set) var loginNeedsApproval = false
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
    var updateAvailability: UpdateAvailability {
        UpdateAvailability.evaluate(busy: busy || updating, running: running,
                                    snapshot: snapshot, prewarming: prewarming)
    }
    var canInstallUpdate: Bool { updateAvailability == .ready }
    var updateBlockReason: String? {
        switch updateAvailability {
        case .ready: return nil
        case .busy: return L("update.block.busy")
        case .activeSession: return L("update.error.activeSession")
        case .modelResident: return L("update.block.model")
        case .unknownHealth: return L("update.block.unknownHealth")
        }
    }
    @Published private(set) var updateAvailableVersion: String?
    @Published private(set) var updateMessage: String?
    @Published private(set) var updating = false
    @Published private(set) var updateProgress: Double?
    @Published private(set) var checkingUpdates = false
    var autoUpdate: Bool {
        get { UpdateChecker.autoUpdateEnabled }
        set { UpdateChecker.autoUpdateEnabled = newValue }
    }
    let api: RuntimeAPI

    init(api: RuntimeAPI = RuntimeAPI()) {
        self.api = api
    }

    let performance = PerformanceUIModel()
    private let agent = AgentManager()
    private let models = ModelStore()
    private let gigaam = GigaamModelStore()
    private let tinyasr = TinyAsrModelStore()
    let optionalModels = OptionalComponentsStore()
    private var operation: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var prewarmTask: Task<Void, Never>?
    /// Set when the Q8 upgrade finished for a user who had asked for the
    /// service; the task's teardown starts the service right after `busy` clears.
    private var panelVisible = false
    private var diagnosticsVisible = false
    private var metricsVisible: Bool { panelVisible || diagnosticsVisible }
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
            await BundledDictionary.installDefaultIfNeeded()
            CommunityDictionaryService.shared.start()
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

    /// True after the on-disk bundle has been replaced. Quit must proceed:
    /// a cancelled terminate leaves this process on the renamed bundle with
    /// no status item, and the relaunch helper then gives up.
    private(set) var updateRelaunchArmed = false

    /// Installs the pending update: download + verify + replace, then relaunch.
    func installUpdate() {
        guard canInstallUpdate, let tag = updateAvailableVersion else {
            updateMessage = updateBlockReason
            return
        }
        updating = true
        updateProgress = nil
        updateMessage = nil
        updateTask = Task { [weak self] in
            do {
                guard let self else { return }
                guard await DictionaryWindowController.shared.prepareForUpdate() else {
                    self.updating = false
                    self.updateMessage = L("update.block.dictionary")
                    return
                }
                try await self.checkUpdatePreflight(allowResident: false)
                let release = try await UpdateChecker.latestRelease()
                guard release.tag_name == tag else { throw AppFailure(L("update.error.network")) }
                try await UpdateChecker.install(from: release, progress: { [weak self] progress in
                    Task { @MainActor in self?.updateProgress = progress }
                }, beforeReplace: { [weak self] in
                    guard let self else { throw CancellationError() }
                    guard await DictionaryWindowController.shared.prepareForUpdate() else {
                        throw AppFailure(L("update.block.dictionary"))
                    }
                    try await self.stopOwnedServiceForUpdate(allowResident: false)
                })
                self.updating = false
                self.updateAvailableVersion = nil
                self.updateProgress = nil
                self.updateRelaunchArmed = true
                self.relaunchApp()
            } catch {
                guard let self else { return }
                self.updating = false
                self.updateProgress = nil
                self.updateMessage = error.localizedDescription
                await self.refresh()
                if self.desiredEnabled, !self.running, !self.busy { self.enable() }
            }
        }
    }
    private var updateTask: Task<Void, Never>?

    private func checkUpdatePreflight(allowResident: Bool) async throws {
        guard !busy else { throw AppFailure(L("update.block.busy")) }
        guard let pid = await agent.processID() else {
            // The LaunchAgent is not ours; a responder on the endpoint belongs to
            // someone else and must never be replaced around (same rule as enable()).
            if (try? await api.health()) != nil { throw AppFailure(L("error.port")) }
            return
        }
        let status = try await api.health()
        guard status.memory?.pid == pid else { throw AppFailure(L("error.port")) }
        try validateUpdateHealth(status, allowResident: allowResident)
    }

    private func validateUpdateHealth(_ status: RuntimeSnapshot, allowResident: Bool) throws {
        switch UpdateAvailability.evaluate(busy: false, running: true, snapshot: status, prewarming: prewarming) {
        case .ready: return
        case .modelResident where allowResident: return
        case .modelResident: throw AppFailure(L("update.block.model"))
        case .unknownHealth: throw AppFailure(L("update.block.unknownHealth"))
        case .activeSession, .busy: throw AppFailure(L("update.error.activeSession"))
        }
    }

    /// Explicit stop action for an idle but resident model. Never silently
    /// stop a recording or queued work; refresh health instead of trusting UI state.
    func stopModelForUpdate() {
        guard updateAvailability == .modelResident, !updating else { return }
        updateTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.stopOwnedServiceForUpdate(allowResident: true)
                self.desiredEnabled = false
                self.updateMessage = nil
            } catch { self.updateMessage = error.localizedDescription }
            await self.refresh()
        }
    }

    private func stopOwnedServiceForUpdate(allowResident: Bool) async throws {
        guard !busy else { throw AppFailure(L("update.block.busy")) }
        busy = true
        defer { busy = false }
        guard let pid = await agent.processID() else {
            // Same ownership rule as the preflight: a listener without our
            // LaunchAgent is a foreign daemon — refuse instead of a silent no-op.
            if (try? await api.health()) != nil { throw AppFailure(L("error.port")) }
            return
        }
        let status = try await api.health()
        guard status.memory?.pid == pid else { throw AppFailure(L("error.port")) }
        try validateUpdateHealth(status, allowResident: allowResident)
        // Cancel future warm-ups before stopping. Wait for daemon, ASR worker
        // and any owned TTS sidecar, rather than only the LaunchAgent PID.
        prewarmTask?.cancel(); prewarmTask = nil; prewarming = false
        // The state check and the stop are not atomic, so the daemon's drain
        // endpoint is the barrier against new external work: after the daemon
        // confirms draining, session/batch/model-load routes answer 503, and
        // the only work that can remain at `bootout` is what a health sample
        // here proves absent. An unreachable daemon has already done half the
        // work, so that case proceeds to the stop without a drain.
        if let finalStatus = try? await api.health() {
            guard finalStatus.memory?.pid == pid else { throw AppFailure(L("error.port")) }
            try validateUpdateHealth(finalStatus, allowResident: allowResident)
            let owned = Set([finalStatus.memory?.pid, finalStatus.worker?.pid, finalStatus.tts?.pid].compactMap { $0 })
                .filter { $0 > 0 && $0 != ProcessInfo.processInfo.processIdentifier }
                .compactMap { pid -> (pid: Int32, start: UInt64)? in
                    let sample = sr_sample_process(pid)
                    guard sample.available else { return nil }
                    return (pid, UInt64(sample.started))
                }
            do {
                try await api.setDrain(true, ttlSeconds: 120)
                let armed = try await api.healthStatus()
                // The flag took on the same daemon; from here no external
                // client can open a session, submit a batch or load a model.
                guard armed.draining, armed.snapshot.memory?.pid == pid else {
                    throw AppFailure(L("error.response"))
                }
                // Draining blocks new admissions; work that slipped in just
                // before must still be gone before the service is stopped.
                try validateUpdateHealth(armed.snapshot, allowResident: allowResident)
                try await agent.stop()
                try await waitOwnedProcessesExit(owned)
            } catch {
                // Best-effort clear so a refused daemon returns to normal; the
                // TTL bounds the flag if this clear fails or the app quits.
                try? await api.setDrain(false)
                throw error
            }
            return
        }
        let owned: [(pid: Int32, start: UInt64)] = []
        try await agent.stop()
        try await waitOwnedProcessesExit(owned)
    }

    /// Resolves once every sampled process exited or was replaced by a new
    /// incarnation (different start time); 50 x 100 ms matches `disable()`.
    private func waitOwnedProcessesExit(_ owned: [(pid: Int32, start: UInt64)]) async throws {
        for _ in 0..<50 {
            let exited = owned.allSatisfy {
                let sample = sr_sample_process($0.pid)
                return !sample.available || UInt64(sample.started) != $0.start
            }
            if exited {
                running = false; snapshot = nil; phase = .off
                return
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw AppFailure(L("error.stop"))
    }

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
            updateRelaunchArmed = false
            updateMessage = L("update.error.relaunch")
        }
    }
    func visibilityChanged(_ visible: Bool) {
        let wasVisible = metricsVisible
        panelVisible = visible
        updateMetricsVisibility(wasVisible: wasVisible)
    }

    func diagnosticsVisibilityChanged(_ visible: Bool) {
        let wasVisible = metricsVisible
        diagnosticsVisible = visible
        updateMetricsVisibility(wasVisible: wasVisible)
    }

    private func updateMetricsVisibility(wasVisible: Bool) {
        guard wasVisible != metricsVisible else { return }
        rates.removeAll()
        processUsage = nil
        beginMonitoring()
    }
    private func beginMonitoring() {
        monitor?.cancel()
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let nanos: UInt64 = self.metricsVisible ? 2_000_000_000 : 10_000_000_000
                do { try await Task.sleep(nanoseconds: nanos) } catch { return }
                if !self.busy { await self.refresh() }
            }
        }
    }
    private func applyHealth(_ status: RuntimeSnapshot) {
        snapshot = status; running = true
        if !status.hasWorker {
            processUsage = nil; rates.removeAll()
            phase = .error; failure = L("error.worker"); return
        }
        failure = nil
        phase = status.processing ? .processing : (sessions > 0 ? .listening : (status.modelLoading ? .loading : (status.modelLoaded ? .ready : .idle)))
        if metricsVisible { updateMetrics(status) }
    }

    func refresh() async {
        guard !busy else { return }
        defer {
            if metricsVisible {
                performance.refresh(daemonPID: running && phase != .error ? snapshot?.memory?.pid : nil)
            }
        }
        refreshASRModelState()
        refreshLogin()
        let ownedPID = await agent.processID()
        // An install/delete operation can begin while processID() is suspended.
        guard !busy else { return }
        guard let pid = ownedPID else {
            running = false; snapshot = nil; processUsage = nil; rates.removeAll()
            if phase != .error { phase = .off }
            return
        }
        do {
            let status = try await api.health()
            guard !busy else { return }
            guard status.memory?.pid == pid else { throw AppFailure(L("error.port")) }
            applyHealth(status)
            guard status.hasWorker else { return }
            // Keep-warm: re-prewarm after an idle unload, on the periodic tick.
            if keepModelWarm { startPrewarm() }
        } catch {
            processUsage = nil; rates.removeAll()
            running = true; phase = .error; failure = error.localizedDescription
        }
    }
    private func updateMetrics(_ status: RuntimeSnapshot) {
        let candidates: [(RuntimeProcessRole, Int32?)] = [
            (.ui, ProcessInfo.processInfo.processIdentifier),
            (.daemon, status.memory?.pid),
            (.worker, status.worker?.pid),
            (.tts, status.tts?.pid),
        ]
        let corePIDs = candidates.prefix(3).compactMap { $0.1 }.filter { $0 > 0 }
        let corePIDsKnown = corePIDs.count == 3 && Set(corePIDs).count == 3
        var seen = Set<Int32>()
        var rows: [RuntimeProcessRow] = []
        let now = ProcessInfo.processInfo.systemUptime
        for (role, candidate) in candidates {
            guard let pid = candidate, pid > 0, seen.insert(pid).inserted else { continue }
            let sample = sr_sample_process(pid)
            guard sample.available else {
                rates.removeValue(forKey: pid)
                rows.append(RuntimeProcessRow(role: role, pid: pid, cpuPercent: nil,
                                              rssBytes: nil, footprintBytes: nil))
                continue
            }
            var rate = rates[pid] ?? CPURate()
            let cpu = rate.sample(identity: "\(pid)/\(sample.started)", time: now, totalNanos: sample.cpu_ns)
            rates[pid] = rate
            rows.append(RuntimeProcessRow(role: role, pid: pid, cpuPercent: cpu,
                                          rssBytes: sample.resident_bytes, footprintBytes: sample.footprint_bytes))
        }
        rates = rates.filter { seen.contains($0.key) }
        processUsage = RuntimeProcessUsage(rows: rows, corePIDsKnown: corePIDsKnown)
    }

    func togglePower() {
        if busy || updating { return }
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

    /// Persist listener settings without replacing model or inference settings.
    /// A running listener keeps its current settings; changes are stored pending.
    func updateConnectionSettings(bindAddress: String, port: UInt16, basePath: String,
                                  corsAllowedOrigins: [String], routeAliases: [String: String],
                                  protocolProfiles: [String: [String: [String: Any]]]? = nil) throws {
        guard !busy else { throw AppFailure(L("connection.error.busy")) }
        let updated = try ConnectionSettingsConfiguration.updating(
            AppPaths.readConfiguration(),
            bindAddress: bindAddress,
            port: port,
            basePath: basePath,
            corsAllowedOrigins: corsAllowedOrigins,
            routeAliases: routeAliases,
            protocolProfiles: protocolProfiles,
            deferUntilNextStart: running
        )
        try AppPaths.writeConfigObject(updated)
    }

    private func promotePendingServerSettings() throws {
        let current = try AppPaths.readConfiguration()
        guard current["pendingServer"] as? [String: Any] != nil else { return }
        let updated = try ConnectionSettingsConfiguration.promotingPending(current)
        try AppPaths.writeConfigObject(updated)
    }

    // MARK: - ASR model files

    private func refreshASRModelState() {
        let exists = models.isInstalled
        let verified = models.isVerifiedInstalled
        if parakeetArtifactExists != exists { parakeetArtifactExists = exists }
        if parakeetInstalled != verified { parakeetInstalled = verified }
        gigaamArtifactExists = gigaam.isInstalled
        gigaamInstalled = gigaam.isVerifiedInstalled
        tinyASRInstalled = AppPaths.tinyASRInstalled
        tinyASRNeedsUpdate = tinyASRInstalled && !TinyAsrModelStore.helperIsCurrent(in: AppPaths.tinyASRDirectory)
        tinyASRArtifactExists = FileManager.default.fileExists(atPath: AppPaths.tinyASRDirectory.path)
        selectedASRModelID = AppPaths.selectedModelID
        asrBackends = Dictionary(uniqueKeysWithValues: ASRModelChoice.allCases.map {
            ($0.id, AppPaths.modelBackend($0.id))
        })
    }

    func isInstalled(_ choice: ASRModelChoice) -> Bool {
        switch choice {
        case .parakeetUltra: parakeetInstalled
        case .gigaam: gigaamInstalled
        case .tinyASR: tinyASRInstalled && !(running && tinyASRNeedsUpdate)
        }
    }

    func hasArtifact(_ choice: ASRModelChoice) -> Bool {
        switch choice {
        case .parakeetUltra: parakeetArtifactExists
        case .gigaam: gigaamArtifactExists
        case .tinyASR: tinyASRArtifactExists
        }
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
        downloadingASRChoice = choice
        operation = Task { [self] in
            defer {
                refreshASRModelState()
                downloadProgress = nil; downloadingASRChoice = nil; busy = false; operation = nil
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
                } else if choice == .tinyASR {
                    // Downloads helper archive + pinned blobs, verifies, stages,
                    // validates and publishes Models/tinyasr-en-ru-uk. The model
                    // is registered but never auto-selected; the user picks it.
                    try await tinyasr.install(progress: progress)
                    try Task.checkCancellation()
                    try AppPaths.registerTinyASR(idleSeconds: WarmModelPolicy.idleSeconds(idleMinutes: idleMinutes, keepWarm: keepModelWarm))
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
        operation = Task { [self] in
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

    // The local API may still select a default for future sessions. The UI
    // deliberately refuses configuration changes while the service is running.
    var canChangeASRConfiguration: Bool {
        !running && !busy && !updating && !prewarming && phase != .starting && phase != .stopping
    }

    func selectASRModel(_ choice: ASRModelChoice) {
        guard canChangeASRConfiguration, isInstalled(choice), selectedASRModelID != choice.id else { return }
        busy = true; failure = nil
        operation = Task {
            defer { refreshASRModelState(); busy = false; operation = nil }
            do {
                try await requireStoppedASRService()
                if choice == .parakeetUltra {
                    try AppPaths.writeConfiguration(idleSeconds: WarmModelPolicy.idleSeconds(idleMinutes: idleMinutes, keepWarm: keepModelWarm), includeParakeet: true)
                } else if choice == .tinyASR {
                    try AppPaths.registerTinyASR(idleSeconds: WarmModelPolicy.idleSeconds(idleMinutes: idleMinutes, keepWarm: keepModelWarm))
                } else {
                    let entries = (try AppPaths.readConfiguration())["models"] as? [String: Any]
                    if entries?[choice.id] == nil {
                        try AppPaths.registerGigaam(idleSeconds: WarmModelPolicy.idleSeconds(idleMinutes: idleMinutes, keepWarm: keepModelWarm))
                    }
                }
                try AppPaths.selectModel(choice.id)
                phase = .off
            } catch { phase = .error; failure = error.localizedDescription }
        }
    }

    func setASRBackend(_ backend: String, for choice: ASRModelChoice) {
        guard canChangeASRConfiguration, isInstalled(choice), ["cpu", "gpu", "ane"].contains(backend),
              choice != .tinyASR || backend == "cpu" else { return }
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
                switch choice {
                case .parakeetUltra: try models.removeInstalled()
                case .gigaam: try gigaam.removeInstalled()
                case .tinyASR:
                    // The whole managed directory is one unit. A manual delete
                    // between the artifact check and this call is not an error:
                    // "already gone" still ends in the unregistered state.
                    do { try FileManager.default.removeItem(at: AppPaths.tinyASRDirectory) }
                    catch let error as NSError
                    where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {}
                }
                try AppPaths.unregisterModel(choice.id)
                phase = .off
            } catch {
                if Task.isCancelled || error is CancellationError { phase = .off }
                else { phase = .error; failure = error.localizedDescription }
            }
        }
    }

    func beginStartup() {
        busy = true
        failure = nil
    }

    /// The one-time warm-up is independent of the periodic keep-warm setting.
    func completeStartup(_ status: RuntimeSnapshot) {
        applyHealth(status)
        selectedASRModelID = status.defaultModel
        busy = false
        operation = nil
        if status.hasWorker { startPrewarm() }
    }

    func enable() {
        guard !busy, !updating else { return }
        beginStartup()
        desiredEnabled = true
        operation = Task { [self] in
            do {
                // Refuse to adopt or kill a developer's manually started server on the same port.
                if let existing = try? await api.health() {
                    guard let ownedPID = await agent.processID(), existing.memory?.pid == ownedPID else {
                        throw AppFailure(L("error.port"))
                    }
                    throw AppFailure(L("error.port"))
                }
                guard await agent.processID() == nil else { throw AppFailure(L("error.port")) }
                try promotePendingServerSettings()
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
                    if !gigaam.isVerifiedInstalled {
                        guard !gigaam.isInstalled else { throw AppFailure(L("asr.unverified")) }
                        phase = .downloading; downloadProgress = nil
                        try await gigaam.downloadModel { [weak self] progress in
                            Task { @MainActor in self?.downloadProgress = progress }
                        }
                        try Task.checkCancellation()
                        try AppPaths.registerGigaam(idleSeconds: WarmModelPolicy.idleSeconds(idleMinutes: idleMinutes, keepWarm: keepModelWarm))
                    }
                    guard gigaam.isVerifiedInstalled else { throw AppFailure(L("asr.unverified")) }
                    if AppPaths.modelBackend(selected) == "ane" {
                        phase = .preparing
                        try await gigaam.prepare()
                    }
                case TinyASRSpec.id:
                    phase = .preparing
                default:
                    throw AppFailure(L("asr.error.selectFirst"))
                }
                try Task.checkCancellation()
                let configured = try AppPaths.readConfiguration()["models"] as? [String: [String: Any]]
                let registration = try await TinyAsrModelStore.prepareForLaunch(
                    selected: selected, configuredPath: configured?[TinyASRSpec.id]?["path"] as? String,
                    installed: AppPaths.tinyASRInstalled, update: tinyasr.ensureCurrentHelper)
                try Task.checkCancellation()
                switch registration {
                case .register:
                    try AppPaths.registerTinyASR(idleSeconds: WarmModelPolicy.idleSeconds(idleMinutes: idleMinutes, keepWarm: keepModelWarm))
                case .unregister:
                    try AppPaths.unregisterModel(TinyASRSpec.id)
                case .unchanged:
                    break
                }
                try AppPaths.writeConfiguration(idleSeconds: WarmModelPolicy.idleSeconds(idleMinutes: idleMinutes, keepWarm: keepModelWarm), includeParakeet: models.isVerifiedInstalled)
                phase = .starting
                try await agent.start(idleSeconds: WarmModelPolicy.idleSeconds(idleMinutes: idleMinutes, keepWarm: keepModelWarm))
                await api.activateConfiguredEndpoint()
                // Child readiness is distinct from launchctl bootstrap success.
                var ready: RuntimeSnapshot?
                for _ in 0..<40 {
                    try Task.checkCancellation()
                    if let pid = await agent.processID(), let status = try? await api.health(), status.memory?.pid == pid, status.hasWorker {
                        ready = status; break
                    }
                    try await Task.sleep(nanoseconds: 250_000_000)
                }
                guard let ready else { throw AppFailure(L("error.ready")) }
                try Task.checkCancellation()
                refreshASRModelState()
                completeStartup(ready)
            } catch {
                desiredEnabled = false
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
                processUsage = nil; failure = nil; rates.removeAll()
            } catch { phase = .error; failure = error.localizedDescription }
            busy = false; operation = nil
        }
    }

    // MARK: - Model prewarm

    /// Starts one fire-and-forget warm-up; never duplicates an in-flight one.
    /// Skipped when the model is already loaded, already loading, or a request
    /// is being served — prewarming never competes with real work.
    private func startPrewarm() {
        guard !updating, !busy, prewarmTask == nil, let id = selectedASRModelID else { return }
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
