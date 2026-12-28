import Foundation
import SpeechRuntimeCore

/// Serialized append-only log: several tasks log at once, and unsynchronized
/// seek+write pairs interleave partial lines.
final class LogSink: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle?
    private let formatter = ISO8601DateFormatter()

    init(url: URL) {
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: url)
    }

    func log(_ line: String) {
        let text = "\(formatter.string(from: Date())) \(line)\n"
        lock.lock()
        defer { lock.unlock() }
        FileHandle.standardError.write(Data(text.utf8))
        guard let handle else { return }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(text.utf8))
    }
}

/// `speech-runtime`: loopback HTTP daemon in front of one `sr-worker` child.
///
/// Flags: --port, --config, --token-file, --worker, --idle-unload <seconds>.
@main
struct Daemon {
    static func main() async {
        var port: UInt16 = 8477
        var configPath = Paths.config.path
        var tokenPath = Paths.token.path
        var workerPath = Paths.workerBinary()
        var idleSeconds = 900

        var arguments = Array(CommandLine.arguments.dropFirst()).makeIterator()
        while let argument = arguments.next() {
            switch argument {
            case "--port": port = UInt16(arguments.next() ?? "") ?? port
            case "--config": configPath = arguments.next() ?? configPath
            case "--token-file": tokenPath = arguments.next() ?? tokenPath
            case "--worker": workerPath = arguments.next() ?? workerPath
            case "--idle-unload": idleSeconds = Int(arguments.next() ?? "") ?? idleSeconds
            case "--help", "-h":
                print("""
                speech-runtime [--port 8477] [--config <path>] [--token-file <path>] [--worker <path>]
                               [--idle-unload <seconds>]

                Config format: {"port": 8477, "idleUnloadSeconds": 900,
                                "models": {"gigaam": {"path": "/abs/model.gguf", "backend": "ane"}}}
                """)
                exit(0)
            default:
                FileHandle.standardError.write(Data("unknown argument \(argument)\n".utf8))
                exit(2)
            }
        }

        try? FileManager.default.createDirectory(at: Paths.support, withIntermediateDirectories: true)
        let sink = LogSink(url: Paths.log)
        let logger: @Sendable (String) -> Void = { sink.log($0) }

        do {
            var config = try RuntimeConfig.load(at: URL(fileURLWithPath: configPath))
            if let flag = ProcessInfo.processInfo.environment["SPEECH_RUNTIME_PORT"], let value = UInt16(flag) {
                port = value
            } else if port == 8477 {
                port = config.port
            }
            config.port = port

            let token = try AuthToken.loadOrCreate(at: URL(fileURLWithPath: tokenPath))
            // Installed app-config.json and GUI share the same Application Support folder.
            // Standalone daemons with custom configs keep their diagnostics separate.
            let diagnostics = URL(fileURLWithPath: configPath).deletingLastPathComponent()
                .appendingPathComponent("Diagnostics", isDirectory: true)
            let profiler = PerformanceProfiler(store: PerformanceStore(directory: diagnostics))
            let worker = WorkerClient(workerPath: workerPath, profiler: profiler, log: logger)
            try await worker.start()
            logger("worker started pid=\(await worker.pid ?? -1) binary=\(workerPath)")

            let idle = IdlePolicy()
            let ttsBinary = ProcessInfo.processInfo.environment["SPEECH_RUNTIME_TTS_BINARY"]
                ?? config.ttsBinary
            let tts = TtsHost(binaryPath: ttsBinary, log: logger)
            let voices = VoiceStore()
            let snapshot = config
            let router = Router(
                token: token, worker: worker, config: { snapshot }, idle: idle,
                tts: tts, voices: voices,
                configURL: URL(fileURLWithPath: configPath), profiler: profiler, log: logger)
            let server = try HTTPServer(bindAddress: config.bindAddress, port: port,
                                        canonicalPath: { method, path in router.canonicalPath(method: method, path: path) }) { request in
                await router.handle(request)
            }
            server.start()
            try Paths.writeActiveServer(ActiveServerEndpoint(bindAddress: config.bindAddress, port: port,
                                                             basePath: config.basePath,
                                                             processID: Int32(getpid())))
            logger("listening on http://\(config.bindAddress):\(port)\(config.basePath) token-file=\(tokenPath)")

            let performanceMonitor = Task.detached(priority: .utility) {
                while !Task.isCancelled {
                    profiler.tick()
                    do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { break }
                }
            }
            let monitor = Task {
                while !Task.isCancelled {
                    do { try await Task.sleep(nanoseconds: 30 * 1_000_000_000) } catch { break }
                    await router.sweepSessions()
                    let generation = await worker.generation
                    let busy = await idle.busyModels(generation: generation)
                    await worker.unloadIdleModels(after: idleSeconds, keeping: busy)
                    // Same policy for the resident TTS model: unload after
                    // `idleSeconds` without a load/synthesize request, but
                    // never while one is in flight.
                    if await tts.ttsIdleSeconds >= TimeInterval(idleSeconds) {
                        await tts.unloadIdleTTS()
                    }
                }
            }

            signal(SIGINT, SIG_IGN)
            signal(SIGTERM, SIG_IGN)
            let done = DispatchSemaphore(value: 0)
            signalSources = [SIGINT, SIGTERM].map { sig in
                let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
                source.setEventHandler { done.signal() }
                source.resume()
                return source
            }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async {
                    done.wait()
                    continuation.resume()
                }
            }
            monitor.cancel()
            server.stop()
            performanceMonitor.cancel()
            await performanceMonitor.value
            profiler.tick(force: true)
            if let activeData = try? Data(contentsOf: Paths.activeServer),
               let active = try? JSONDecoder().decode(ActiveServerEndpoint.self, from: activeData),
               active.processID == Int32(getpid()) {
                try? FileManager.default.removeItem(at: Paths.activeServer)
            }
            await worker.stop()
            logger("stopped")
        } catch {
            logger("fatal: \(error)")
            FileHandle.standardError.write(Data("speech-runtime: \(error)\n".utf8))
            exit(1)
        }
    }
}

private var signalSources: [any DispatchSourceSignal] = []
