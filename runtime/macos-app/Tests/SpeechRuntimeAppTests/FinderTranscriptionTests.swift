import AVFoundation
import Foundation
import XCTest
@testable import SpeechRuntimeApp

final class FinderTranscriptionTests: XCTestCase {
    func testTimeRangesUseSampleBoundariesAndHours() {
        XCTAssertEqual(FinderTranscriptionQueue.timeRange(start: 0, end: 30 * 16_000), "[00:00:00.000 – 00:00:30.000] ")
        XCTAssertEqual(FinderTranscriptionQueue.timeRange(start: 3_661_250 * 16, end: 3_661_500 * 16), "[01:01:01.250 – 01:01:01.500] ")
    }

    func testAccumulatorPreservesRepeatedLyricsAndChunkWhitespace() {
        var transcript = FinderTranscriptAccumulator()
        let verse = "Корабль летит над городом, красные огни горят, ветер уносит знакомую мелодию, ночь хранит наши тайны снова и снова каждый вечер.\n\nНовый куплет начинается здесь."
        for _ in 0..<4 { transcript.append(verse) }
        XCTAssertEqual(transcript.text, Array(repeating: verse, count: 4).joined(separator: "\n\n"))
    }

    func testWindowBufferIsBoundedAndCarriesOverlapIntoNextWindow() throws {
        var windows = FinderWindowBuffer(windowFrames: 10, overlapFrames: 2)
        windows.append((0..<11).map(Float.init))
        XCTAssertNil(windows.takeReady())
        windows.append([11, 12])
        XCTAssertEqual(try XCTUnwrap(windows.takeReady()), (0..<12).map(Float.init))
        XCTAssertEqual(windows.pending, [10, 11, 12])
        windows.append((13...22).map(Float.init))
        XCTAssertEqual(try XCTUnwrap(windows.takeReady()), (10..<22).map(Float.init))
        XCTAssertEqual(windows.finish(), [20, 21, 22])
    }

    func testLongSyntheticFileReachesBatchAPIWithoutOverlapAndCoversFinalTail() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FinderLongFile-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try Self.makeMarkedAudio(seconds: 95, in: directory)
        let tokenURL = directory.appendingPathComponent("token")
        try "test-token".write(to: tokenURL, atomically: true, encoding: .utf8)

        let canonicalFrames = 95 * 16_000
        let windowFrames = 30 * 16_000
        let recorder = FinderBatchRequestRecorder()
        let api = RuntimeAPI(tokenURL: tokenURL) { request in
            let ordinal = await recorder.record(request)
            let body = Data("{\"text\":\"window-\(ordinal)\"}".utf8)
            return (body, HTTPURLResponse(url: request.url!, statusCode: 200,
                                          httpVersion: "HTTP/1.1", headerFields: nil)!)
        }
        let job = FinderJob(id: UUID(), source: source, model: "test-model")
        let text = try await FinderTranscriptionQueue.process(job: job, api: api) { _, _ in }

        let requests = await recorder.requests
        XCTAssertEqual(requests.count, 4, "95 seconds should produce three full windows and one final tail request")
        let first = try XCTUnwrap(requests.first)
        let final = try XCTUnwrap(requests.last)
        let firstPCM = try Self.floatSamples(from: try XCTUnwrap(first.httpBody))
        let thirdPCM = try Self.floatSamples(from: try XCTUnwrap(requests[2].httpBody))
        let finalPCM = try Self.floatSamples(from: try XCTUnwrap(final.httpBody))
        XCTAssertEqual(firstPCM.count, windowFrames)
        XCTAssertEqual(finalPCM.count, canonicalFrames - 3 * windowFrames)
        XCTAssertEqual(firstPCM[5 * 16_000], 0.05, accuracy: 0.005)
        XCTAssertEqual(thirdPCM[5 * 16_000], 0.65, accuracy: 0.005)
        XCTAssertEqual(finalPCM[3 * 16_000], 0.93, accuracy: 0.005)
        // Check 20 ms before EOF: the resampling filter can ring on its final frame.
        XCTAssertEqual(finalPCM[finalPCM.count - 320], 0.94, accuracy: 0.005,
                       "the final source marker must reach the ASR request before resampler flush")
        XCTAssertEqual(try Self.floatSamples(from: try XCTUnwrap(requests[1].httpBody)).first!, 0.30, accuracy: 0.005)
        XCTAssertEqual(try Self.floatSamples(from: try XCTUnwrap(requests[2].httpBody)).first!, 0.60, accuracy: 0.005)
        XCTAssertEqual(finalPCM.first!, 0.90, accuracy: 0.005)
        XCTAssertEqual(requests.reduce(0) { $0 + (($1.httpBody?.count ?? 0) / 4) }, canonicalFrames,
                       "the resampled requests must cover each source frame exactly once, including converter flush output")
        XCTAssertEqual(text, "window-1\n\nwindow-2\n\nwindow-3\n\nwindow-4\n",
                       "every API response, including the final tail, must contribute to the transcript")
    }

    func testOverLimitDiarizationFailsInsteadOfDroppingSpeakers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FinderDiarizationLimit-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try Self.makeMarkedAudio(seconds: 2, in: directory)
        let tokenURL = directory.appendingPathComponent("token")
        try "test-token".write(to: tokenURL, atomically: true, encoding: .utf8)
        let api = RuntimeAPI(tokenURL: tokenURL) { request in
            XCTFail("ASR must not run after the diarization size limit: \(request.url!)")
            throw URLError(.cancelled)
        }
        do {
            _ = try await FinderTranscriptionQueue.process(
                job: FinderJob(id: UUID(), source: source, model: "test-model"),
                api: api, useDiarization: true, diarizationFrameLimit: 16_000
            ) { _, _ in }
            XCTFail("expected diarization limit error")
        } catch let error as AppFailure {
            XCTAssertEqual(error.message, L("finder.diarization.limit"))
        }
    }

    func testDiarizationSendsOneRawPCMRequestForTheWholeFile() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FinderDiarizationOnePass-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try Self.makeMarkedAudio(seconds: 2, in: directory)
        let tokenURL = directory.appendingPathComponent("token")
        try "test-token".write(to: tokenURL, atomically: true, encoding: .utf8)
        let recorder = FinderBatchRequestRecorder()
        let api = RuntimeAPI(tokenURL: tokenURL) { request in
            let path = request.url!.path
            if path.hasSuffix("/v1/diarization") {
                return (Data("{\"modes\":{\"nemotron\":{\"available\":true,\"model_available\":true}}}".utf8),
                        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
            }
            if path.hasSuffix("/v1/audio/diarization") {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Sample-Format"), "s16le")
                let body = try XCTUnwrap(request.httpBody)
                await recorder.recordDiarization(durationMs: 2_000, wavBytes: body.count)
                let turns: [[String: Any]] = [[
                    "speaker_id": "remote:1", "start_ms": 0, "end_ms": 2_000,
                ]]
                let reply = try JSONSerialization.data(withJSONObject: ["turns": turns])
                return (reply, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
            }
            _ = await recorder.record(request)
            return (Data("{\"text\":\"complete\"}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
        }
        let text = try await FinderTranscriptionQueue.process(
            job: FinderJob(id: UUID(), source: source, model: "test-model"),
            api: api, useDiarization: true
        ) { amount, phase in await recorder.recordProgress(amount, phase: phase) }
        let diarizations = await recorder.diarizationRequests
        XCTAssertEqual(diarizations.count, 1, "one Wavo request must cover the whole file")
        XCTAssertEqual(diarizations.first?.wavBytes, 2 * 16_000 * 2)
        let progressUpdates = await recorder.progressUpdates
        XCTAssertTrue(progressUpdates.contains { $0.phase == .decoding })
        XCTAssertTrue(progressUpdates.contains { $0.phase == .diarizing })
        XCTAssertTrue(progressUpdates.contains { $0.phase == .transcribing })
        XCTAssertTrue(progressUpdates.filter { $0.phase == .decoding }.allSatisfy { $0.fraction <= 0.10 })
        XCTAssertEqual(progressUpdates.first { $0.phase == .diarizing }?.fraction, 0.10)
        XCTAssertEqual(progressUpdates.first { $0.phase == .transcribing }?.fraction, 0.15)
        XCTAssertTrue(progressUpdates.filter { $0.phase == .transcribing }.contains { $0.fraction >= 0.90 })
        XCTAssertTrue(zip(progressUpdates, progressUpdates.dropFirst()).allSatisfy { $0.0.fraction <= $0.1.fraction })
        XCTAssertEqual(progressUpdates.last?.phase, .transcribing)
        XCTAssertEqual(progressUpdates.last?.fraction, 0.99)
        XCTAssertTrue(text.contains(String(format: L("finder.diarization.speaker"), 1, "complete")))
        XCTAssertFalse(text.contains(String(format: L("finder.diarization.chunk"), 1, "00:00:00", "00:00:02")))
    }

    func testDiarizationMergeOnlyJoinsSameSpeakerAcrossAtMostOneSecond() {
        let merged = FinderTranscriptionQueue.mergeDiarizationTurns([
            FinderDiarizationTurn(speaker: 1, startMs: 0, endMs: 1_000),
            FinderDiarizationTurn(speaker: 1, startMs: 1_700, endMs: 2_500),
            FinderDiarizationTurn(speaker: 2, startMs: 2_600, endMs: 3_000),
            FinderDiarizationTurn(speaker: 1, startMs: 3_500, endMs: 4_000),
            FinderDiarizationTurn(speaker: 1, startMs: 5_001, endMs: 6_000),
        ])
        XCTAssertEqual(merged, [
            FinderDiarizationTurn(speaker: 1, startMs: 0, endMs: 2_500),
            FinderDiarizationTurn(speaker: 2, startMs: 2_600, endMs: 3_000),
            FinderDiarizationTurn(speaker: 1, startMs: 3_500, endMs: 4_000),
            FinderDiarizationTurn(speaker: 1, startMs: 5_001, endMs: 6_000),
        ])
        let tight = FinderTranscriptionQueue.mergeDiarizationTurns([
            FinderDiarizationTurn(speaker: 1, startMs: 0, endMs: 400),
            FinderDiarizationTurn(speaker: 1, startMs: 900, endMs: 1_200),
            FinderDiarizationTurn(speaker: 2, startMs: 1_500, endMs: 1_800),
        ])
        XCTAssertEqual(tight, [
            FinderDiarizationTurn(speaker: 1, startMs: 0, endMs: 1_200),
            FinderDiarizationTurn(speaker: 2, startMs: 1_500, endMs: 1_800),
        ])
    }

    func testShortUnknownGapsAreSkippedButTwoSecondsRemainTranscribable() {
        XCTAssertFalse(FinderTranscriptionQueue.shouldTranscribeUnknownGap(frames: 31_999))
        XCTAssertFalse(FinderTranscriptionQueue.shouldTranscribeUnknownGap(frames: 16_000))
        XCTAssertTrue(FinderTranscriptionQueue.shouldTranscribeUnknownGap(frames: 32_000))
    }

    func testDiarizedOutputOmitsOnlyExactVocalFillers() {
        for filler in ["Mm-hmm.", " (MHM)! ", "Хм.", "Э-э"] {
            XCTAssertTrue(FinderDiarizationOutputFilter.shouldOmit(filler), filler)
        }
        for meaningful in ["да", "нет", "угу", "ага", "yes", "no", "Mm-hmm, да"] {
            XCTAssertFalse(FinderDiarizationOutputFilter.shouldOmit(meaningful), meaningful)
        }
    }

    func testDiarizedTXTFiltersFillerButKeepsYesAndNoReplies() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FinderDiarizationFillers-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try Self.makeMarkedAudio(seconds: 2, in: directory)
        let tokenURL = directory.appendingPathComponent("token")
        try "test-token".write(to: tokenURL, atomically: true, encoding: .utf8)
        let recorder = FinderBatchRequestRecorder()
        let api = RuntimeAPI(tokenURL: tokenURL) { request in
            if request.url!.path.hasSuffix("/v1/diarization") {
                return (Data("{\"modes\":{\"nemotron\":{\"available\":true,\"model_available\":true}}}".utf8),
                        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
            }
            if request.url!.path.hasSuffix("/v1/audio/diarization") {
                let turns: [[String: Any]] = [
                    ["speaker_id": "remote:1", "start_ms": 0, "end_ms": 1_000],
                    ["speaker_id": "remote:2", "start_ms": 1_000, "end_ms": 2_000],
                ]
                return (try JSONSerialization.data(withJSONObject: ["turns": turns]),
                        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
            }
            let ordinal = await recorder.record(request)
            let text = ordinal == 1 ? "Mm-hmm." : "да"
            return (Data("{\"text\":\"\(text)\"}".utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
        }

        let text = try await FinderTranscriptionQueue.process(
            job: FinderJob(id: UUID(), source: source, model: "test-model"),
            api: api, useDiarization: true
        ) { _, _ in }

        let asrRequestCount = await recorder.requests.count
        XCTAssertEqual(asrRequestCount, 2, "the filter must run after both ASR requests")
        XCTAssertFalse(text.contains("Mm-hmm"))
        XCTAssertTrue(text.contains(String(format: L("finder.diarization.speaker"), 2, "да")))
        XCTAssertFalse(text.contains(String(format: L("finder.diarization.speaker"), 1, "Mm-hmm.")))
    }

    func testDiarizationSkipsShortUnknownGapsAndKeepsLongTail() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FinderDiarizationGaps-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try Self.makeMarkedAudio(seconds: 6, in: directory)
        let tokenURL = directory.appendingPathComponent("token")
        try "test-token".write(to: tokenURL, atomically: true, encoding: .utf8)
        let recorder = FinderBatchRequestRecorder()
        let api = RuntimeAPI(tokenURL: tokenURL) { request in
            let path = request.url!.path
            if path.hasSuffix("/v1/diarization") {
                return (Data("{\"modes\":{\"nemotron\":{\"available\":true,\"model_available\":true}}}".utf8),
                        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
            }
            if path.hasSuffix("/v1/audio/diarization") {
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Sample-Format"), "s16le")
                let turns: [[String: Any]] = [
                    ["speaker_id": "remote:1", "start_ms": 500, "end_ms": 1_500],
                    ["speaker_id": "remote:1", "start_ms": 2_200, "end_ms": 3_000],
                    ["speaker_id": "remote:2", "start_ms": 3_400, "end_ms": 3_500],
                ]
                return (try JSONSerialization.data(withJSONObject: ["turns": turns]),
                        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
            }
            let ordinal = await recorder.record(request)
            return (Data("{\"text\":\"asr-\(ordinal)\"}".utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
        }
        let text = try await FinderTranscriptionQueue.process(
            job: FinderJob(id: UUID(), source: source, model: "test-model"),
            api: api, useDiarization: true, diarizationFrameLimit: 10 * 16_000
        ) { _, _ in }
        let asrRequests = await recorder.requests.count
        XCTAssertEqual(asrRequests, 3, "merged first speaker turn and long unknown tail should be transcribed; short unknown gaps should not be separate requests")
        XCTAssertTrue(text.contains(String(format: L("finder.diarization.speaker"), 1, "asr-1")))
        XCTAssertTrue(text.contains(String(format: L("finder.diarization.speaker"), 2, "asr-2")))
        XCTAssertTrue(text.contains(String(format: L("finder.diarization.unknownSpeaker"), "asr-3")))
    }

    func testPersistTranscriptKeepsWindowParagraphsWhenFormattingIsEnabled() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FinderParagraphPersistence-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("video.mp4")
        let rawText = "Первая часть окна.\n\nВторая часть окна."
        let options = FinderNormalizationOptions(enabled: true, cleanup: true)
        let files = try await FinderTranscriptionQueue.persistTranscript(rawText: rawText, for: source, options: options) { text in
            XCTAssertEqual(text, rawText)
            return FinderNormalizationResponse(text: text, warnings: [])
        }
        XCTAssertEqual(try String(contentsOf: files.outputURL, encoding: .utf8), rawText)
    }

    func testRepeatedLyricResultSurvivesAllWindowsAndFinalTail() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FinderRepeatedLyric-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try Self.makeMarkedAudio(seconds: 95, in: directory)
        let tokenURL = directory.appendingPathComponent("token")
        try "test-token".write(to: tokenURL, atomically: true, encoding: .utf8)
        let verse = "Корабль летит над городом, красные огни горят, ветер уносит знакомую мелодию, ночь хранит наши тайны снова и снова каждый вечер."
        let recorder = FinderBatchRequestRecorder()
        let api = RuntimeAPI(tokenURL: tokenURL) { request in
            _ = await recorder.record(request)
            let body = try JSONSerialization.data(withJSONObject: ["text": verse])
            return (body, HTTPURLResponse(url: request.url!, statusCode: 200,
                                          httpVersion: "HTTP/1.1", headerFields: nil)!)
        }
        let text = try await FinderTranscriptionQueue.process(
            job: FinderJob(id: UUID(), source: source, model: "test-model"), api: api
        ) { _, _ in }
        let requests = await recorder.requests
        XCTAssertEqual(requests.count, 4)
        XCTAssertEqual(text, Array(repeating: verse, count: 4).joined(separator: "\n\n") + "\n")
    }

    func testLiveLongAudioFinderPipelineWhenOptedIn() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["SR_FINDER_AUDIO_PATH"] else {
            throw XCTSkip("Set SR_FINDER_AUDIO_PATH to opt in to the local runtime integration check.")
        }
        guard let model = env["SR_FINDER_MODEL"] ?? AppPaths.selectedModelID else {
            throw XCTSkip("Select a configured ASR model or set SR_FINDER_MODEL.")
        }
        let source = URL(fileURLWithPath: path)
        let expectedTail = env["SR_FINDER_EXPECTED_TAIL"] ?? "Фиолетовый корабль завершает длинную проверку"
        let start = Date()
        let text = try await FinderTranscriptionQueue.process(
            job: FinderJob(id: UUID(), source: source, model: model), api: RuntimeAPI()
        ) { _, _ in }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertFalse(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertTrue(text.localizedCaseInsensitiveContains(expectedTail),
                      "the expected spoken tail marker must survive all Finder windows")
        print("Finder live audio pipeline elapsed: \(String(format: "%.2f", elapsed))s; transcript characters: \(text.count)")
    }

    func testLiveDiarizationFinderPipelineWhenOptedIn() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["SR_FINDER_DIARIZATION_AUDIO_PATH"] else {
            throw XCTSkip("Set SR_FINDER_DIARIZATION_AUDIO_PATH to opt in to the local Nemotron diarization integration check.")
        }
        guard let model = env["SR_FINDER_MODEL"] ?? AppPaths.selectedModelID else {
            throw XCTSkip("Select a configured ASR model or set SR_FINDER_MODEL.")
        }
        let source = URL(fileURLWithPath: path)
        let start = Date()
        let text = try await FinderTranscriptionQueue.process(
            job: FinderJob(id: UUID(), source: source, model: model),
            api: RuntimeAPI(), useDiarization: true
        ) { _, _ in }
        if env["SR_FINDER_DIARIZATION_SAVE"] == "1" {
            let files = try await FinderTranscriptionQueue.persistTranscript(
                rawText: text, for: source, options: FinderNormalizationOptions(enabled: true)
            ) { raw in
                let result = try await RuntimeAPI().formatText(raw, cleanup: true,
                    paragraphPauseMs: 2_000, applyDictionary: true)
                return FinderNormalizationResponse(result)
            }
            print("Finder live diarization output: \(files.outputURL.path)")
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertFalse(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        let speakerPrefix = L("finder.diarization.speaker").components(separatedBy: "%1$d").first ?? ""
        let speakerLabels = text.components(separatedBy: .newlines).filter { $0.hasPrefix(speakerPrefix) }.count
        XCTAssertGreaterThan(speakerLabels, 0, "diarized output must contain speaker labels")
        print("Finder live diarization elapsed: \(String(format: "%.2f", elapsed))s; transcript characters: \(text.count); speaker labels: \(speakerLabels)")
    }

    func testAtomicTranscriptSavePreservesSourceAndNeverOverwritesCollision() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FinderTranscriptionTests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("meeting recording.wav")
        let original = Data([0, 1, 2, 3, 255])
        try original.write(to: source)
        let result = try FinderTranscriptionQueue.writeTranscript("Привет, Kubernetes.\n", for: source)
        XCTAssertEqual(result.lastPathComponent, "meeting recording.txt")
        XCTAssertEqual(try Data(contentsOf: result), Data("Привет, Kubernetes.\n".utf8))
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: result.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try Data(contentsOf: source), original)

        XCTAssertEqual(try FinderTranscriptionQueue.writeTranscript("replacement\n", for: source).lastPathComponent, "meeting recording 1.txt")
        XCTAssertEqual(try Data(contentsOf: result), Data("Привет, Kubernetes.\n".utf8))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix(".speech-runtime-") }
        XCTAssertTrue(leftovers.isEmpty)
    }

    func testAtomicTranscriptSaveTreatsSymlinkAsCollision() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FinderSymlinkTests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("recording.wav")
        try Data([1, 2, 3]).write(to: source)
        let target = directory.appendingPathComponent("target.txt")
        let output = directory.appendingPathComponent("recording.txt")
        try Data("keep".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: output, withDestinationURL: target)
        XCTAssertEqual(try FinderTranscriptionQueue.writeTranscript("replace", for: source).lastPathComponent, "recording 1.txt")
        XCTAssertEqual(try Data(contentsOf: target), Data("keep".utf8))
        XCTAssertTrue(try FileManager.default.destinationOfSymbolicLink(atPath: output.path).contains("target.txt"))
    }

    func testMapTransportErrorReplacesConnectionFailuresWithServiceOffMessage() throws {
        for code in [NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost, NSURLErrorTimedOut, NSURLErrorCannotFindHost] {
            let mapped = FinderTranscriptionQueue.mapTransportError(NSError(domain: NSURLErrorDomain, code: code))
            let failure = try XCTUnwrap(mapped as? AppFailure, "HTTP error \(code) must map to AppFailure")
            XCTAssertEqual(failure.message, L("finder.error.serviceOff"))
        }
        let unrelated = NSError(domain: "SpeechRuntimeTests", code: 42)
        let passed = FinderTranscriptionQueue.mapTransportError(unrelated)
        XCTAssertTrue((passed as NSError) === unrelated, "unrelated errors must pass through unchanged")
    }

    private static func floatSamples(from data: Data) throws -> [Float] {
        guard data.count.isMultiple(of: MemoryLayout<UInt32>.size) else {
            throw NSError(domain: "FinderTranscriptionTests", code: 1)
        }
        return stride(from: 0, to: data.count, by: 4).map { offset in
            let bits = UInt32(data[offset])
                | UInt32(data[offset + 1]) << 8
                | UInt32(data[offset + 2]) << 16
                | UInt32(data[offset + 3]) << 24
            return Float(bitPattern: bits)
        }
    }

    private static func makeMarkedAudio(seconds: Int, in directory: URL) throws -> URL {
        let source = directory.appendingPathComponent("long-\(seconds).wav")
        let inputRate = 48_000
        let inputFrames = seconds * inputRate
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                   sampleRate: Double(inputRate),
                                   channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(inputFrames))!
        buffer.frameLength = AVAudioFrameCount(inputFrames)
        let samples = try XCTUnwrap(buffer.floatChannelData?.pointee)
        for frame in 0..<inputFrames {
            // Stable one-second markers make later windows and the final tail observable.
            samples[frame] = Float(frame / inputRate) / 100
        }
        do {
            let writer = try AVAudioFile(forWriting: source, settings: format.settings,
                                         commonFormat: .pcmFormatFloat32, interleaved: false)
            try writer.write(from: buffer)
        }
        return source
    }

    @MainActor
    func testFailedNormalizationCanRetryWithoutRunningASRAgain() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FinderRecovery-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try Self.makeMarkedAudio(seconds: 1, in: directory)
        let token = directory.appendingPathComponent("token")
        try "token".write(to: token, atomically: true, encoding: .utf8)
        let recorder = FinderRecoveryRecorder()
        let api = RuntimeAPI(tokenURL: token) { request in await recorder.respond(request) }
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "liveNemotronEnabled")
        defaults.set(false, forKey: "liveNemotronEnabled")
        defer { if let previous { defaults.set(previous, forKey: "liveNemotronEnabled") } else { defaults.removeObject(forKey: "liveNemotronEnabled") } }
        let queue = FinderTranscriptionQueue(api: api, normalizeWithDictionary: true, validateModel: { _ in })
        try queue.enqueue([source], model: "test")
        queue.start()
        for _ in 0..<100 {
            if queue.jobs.first?.state == .failed { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let id = try XCTUnwrap(queue.jobs.first?.id)
        XCTAssertEqual(queue.jobs.first?.recoveryText, "raw transcript\n", queue.jobs.first?.detail ?? "no job")
        XCTAssertEqual(queue.jobs.first?.normalizationOptions?.enabled, true, queue.jobs.first?.detail ?? "no job")
        queue.clearFinished()
        XCTAssertEqual(queue.jobs.count, 1)
        queue.retryRecoveredTranscript(id)
        for _ in 0..<100 {
            if queue.jobs.first?.state == .complete { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(queue.jobs.first?.state, .complete, queue.jobs.first?.detail ?? "no job")
        XCTAssertNil(queue.jobs.first?.recoveryText)
        let counts = await recorder.counts()
        XCTAssertEqual(counts.0, 1)
        XCTAssertEqual(counts.1, 2)
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("long-1.txt"), encoding: .utf8), "formatted\n")
    }

    @MainActor
    func testStartFailsQueuedJobsWhenServiceIsNotReady() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FinderQueueStartTests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("clip.wav")
        try Data([0, 1, 2, 3]).write(to: source)
        var attempts = 0
        let queue = FinderTranscriptionQueue(
            ensureRuntimeReady: { attempts += 1; throw AppFailure("service is off") },
            validateModel: { _ in })
        try queue.enqueue([source], model: "test-model")
        queue.start()
        for _ in 0..<40 {
            if queue.jobs.allSatisfy({ $0.state == .failed }) { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(queue.jobs.map(\.state), [.failed])
        XCTAssertEqual(queue.jobs.first?.detail, "service is off")
        XCTAssertEqual(queue.readinessError, "service is off")
        XCTAssertTrue(queue.canRetryReadinessFailure)
        queue.retryReadinessFailures()
        for _ in 0..<40 {
            if attempts == 2 && queue.jobs.allSatisfy({ $0.state == .failed }) { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(queue.jobs.map(\.state), [.failed])
        queue.clearFinished()
        XCTAssertFalse(queue.canRetryReadinessFailure)
    }
}

private actor FinderBatchRequestRecorder {
    private(set) var requests: [URLRequest] = []
    private(set) var diarizationRequests: [(durationMs: Int, wavBytes: Int)] = []
    private(set) var progressUpdates: [(fraction: Double, phase: FinderJob.State)] = []
    func recordDiarization(durationMs: Int, wavBytes: Int) -> Int {
        diarizationRequests.append((durationMs, wavBytes))
        return diarizationRequests.count
    }
    func recordProgress(_ fraction: Double, phase: FinderJob.State) {
        progressUpdates.append((fraction, phase))
    }
    func record(_ request: URLRequest) -> Int {
        requests.append(request)
        return requests.count
    }
}

private actor FinderRecoveryRecorder {
    private var asr = 0
    private var format = 0
    func counts() -> (Int, Int) { (asr, format) }
    func respond(_ request: URLRequest) -> (Data, URLResponse) {
        let path = request.url!.path
        var status = 200
        let data: Data
        if path.hasSuffix("/transcriptions") {
            asr += 1
            data = Data(#"{"text":"raw transcript"}"#.utf8)
        } else if path.hasSuffix("/format") {
            format += 1
            if format == 1 { status = 500; data = Data(#"{"error":"offline"}"#.utf8) }
            else { data = Data(#"{"raw_text":"raw transcript\n","formatted_text":"formatted\n","segments":[],"edits":[],"warnings":[]}"#.utf8) }
        } else { data = Data(#"{"ok":true}"#.utf8) }
        return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}
