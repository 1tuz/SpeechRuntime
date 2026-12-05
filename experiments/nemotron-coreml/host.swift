// Standalone offline host loop for NVIDIA Nemotron-3 diarization CoreML split graph.
// Host-state follows NVIDIA NeMo SortformerModules.streaming_update_async (batch=1)
// and the published model config:
// https://github.com/NVIDIA/NeMo/blob/main/nemo/collections/asr/modules/sortformer_modules.py
// The independently written host is cross-checked against FluidAudio's Apache-2.0
// Nemotron3 implementation (algorithm reference only; no dependency or copied file):
// https://github.com/FluidInference/FluidAudio/tree/main/Sources/FluidAudio/Diarizer/Nemotron3
// CoreML conversion assets: FluidInference/nemotron-3-diarization-coreml. The source
// checkpoint is NVIDIA Nemotron-3-Diarization (OpenMDW-1.1). This file does not depend
// on or embed FluidAudio.
import Accelerate
import AVFoundation
import CoreML
import Foundation

private let melBins = 128, fftSize = 512, winSize = 400, hop = 160
private let encoderSubsample = 8, encDims = 512, speakers = 8
private let coreEnc = 128, rightEnc = 4, fifoCap = 40, cacheCap = 264
private let updatePeriod = 40, packedT = 436, chunkEnc = coreEnc + rightEnc
private let logGuard: Float = pow(2, -24)

struct State {
    var cache = [Float](repeating: 0, count: cacheCap * encDims)
    var cachePred = [Float](repeating: 0, count: cacheCap * speakers)
    var cacheLen = 0
    var cacheCompressed = false
    var fifo = [Float](repeating: 0, count: fifoCap * encDims)
    var fifoPred = [Float](repeating: 0, count: fifoCap * speakers)
    var fifoLen = 0
}

func readAudio16k(_ url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    let sourceFormat = file.processingFormat
    let sourceCount = AVAudioFrameCount(file.length)
    guard let source = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: sourceCount) else {
        throw NSError(domain: "NemotronHost", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not allocate audio buffer"])
    }
    try file.read(into: source)
    let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
        throw NSError(domain: "NemotronHost", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not create 16 kHz mono converter"])
    }
    let ratio = 16_000 / sourceFormat.sampleRate
    let capacity = AVAudioFrameCount(ceil(Double(source.frameLength) * ratio) + 32)
    guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
        throw NSError(domain: "NemotronHost", code: 3, userInfo: [NSLocalizedDescriptionKey: "Could not allocate converted audio"])
    }
    var supplied = false
    var conversionError: NSError?
    converter.convert(to: output, error: &conversionError) { _, status in
        if supplied { status.pointee = .noDataNow; return nil }
        supplied = true
        status.pointee = .haveData
        return source
    }
    if let conversionError { throw conversionError }
    guard let samples = output.floatChannelData?[0] else { throw NSError(domain: "NemotronHost", code: 4) }
    return Array(UnsafeBufferPointer(start: samples, count: Int(output.frameLength)))
}

func hzToMel(_ hz: Float) -> Float {
    let fsp: Float = 200 / 3
    let minLogHz: Float = 1000
    let minLogMel: Float = minLogHz / fsp
    let step: Float = log(Float(6.4)) / 27
    return hz >= minLogHz ? minLogMel + log(hz / minLogHz) / step : hz / fsp
}
func melToHz(_ mel: Float) -> Float {
    let fsp: Float = 200 / 3
    let minLogHz: Float = 1000
    let minLogMel: Float = minLogHz / fsp
    let step: Float = log(Float(6.4)) / 27
    return mel >= minLogMel ? minLogHz * exp(step * (mel - minLogMel)) : fsp * mel
}

// NeMo frontend geometry: center-zero-padded STFT, symmetric Hann, power spectrum,
// Slaney-normalized mel filterbank, log(power + 2^-24), no normalization.
func makeMels(_ audio: [Float]) -> [Float] {
    let frames = 1 + (audio.count + fftSize - winSize) / hop
    let pad = fftSize / 2, paddedCount = audio.count + 2 * pad
    var pre = [Float](repeating: 0, count: paddedCount)
    if !audio.isEmpty {
        pre[pad] = audio[0]
        if audio.count > 1 { for i in 1..<audio.count { pre[pad + i] = audio[i] - 0.97 * audio[i - 1] } }
    }
    let offset = (fftSize - winSize) / 2
    var window = [Float](repeating: 0, count: winSize)
    for i in 0..<winSize { window[i] = 0.5 * (1 - cos(2 * Float.pi * Float(i) / Float(winSize - 1))) }
    let freqCount = fftSize / 2 + 1
    let melMin = hzToMel(0), melMax = hzToMel(8000)
    let points = (0..<(melBins + 2)).map { melToHz(melMin + Float($0) * (melMax - melMin) / Float(melBins + 1)) }
    var filter = [Float](repeating: 0, count: melBins * freqCount)
    for m in 0..<melBins {
        let left = points[m], center = points[m + 1], right = points[m + 2], norm = 2 / (right - left)
        for f in 0..<freqCount {
            let hz = Float(f) * 16_000 / Float(fftSize)
            if hz >= left && hz < center { filter[m * freqCount + f] = norm * (hz - left) / (center - left) }
            else if hz >= center && hz <= right { filter[m * freqCount + f] = norm * (right - hz) / (right - center) }
        }
    }
    guard let fft = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(fftSize), .FORWARD) else { fatalError("vDSP FFT setup failed") }
    defer { vDSP_DFT_DestroySetup(fft) }
    var reIn = [Float](repeating: 0, count: fftSize), imIn = reIn, reOut = reIn, imOut = reIn
    var power = [Float](repeating: 0, count: freqCount), melFrame = [Float](repeating: 0, count: melBins)
    var result = [Float](repeating: 0, count: frames * melBins)
    for frame in 0..<frames {
        reIn.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
        imIn.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
        let start = frame * hop + offset
        for i in 0..<winSize {
            let j = start + i
            if j < paddedCount { reIn[offset + i] = pre[j] * window[i] }
        }
        vDSP_DFT_Execute(fft, reIn, imIn, &reOut, &imOut)
        for f in 0..<freqCount { power[f] = reOut[f] * reOut[f] + imOut[f] * imOut[f] }
        filter.withUnsafeBufferPointer { fp in power.withUnsafeBufferPointer { pp in melFrame.withUnsafeMutableBufferPointer { mp in
            vDSP_mmul(fp.baseAddress!, 1, pp.baseAddress!, 1, mp.baseAddress!, 1, vDSP_Length(melBins), 1, vDSP_Length(freqCount))
        } } }
        for m in 0..<melBins { result[frame * melBins + m] = log(melFrame[m] + logGuard) }
    }
    return result
}

func floatValues(_ array: MLMultiArray) -> [Float] {
    let shape = array.shape.map(\.intValue), strides = array.strides.map(\.intValue)
    guard shape.count == 3 else { fatalError("unexpected output shape \(shape)") }
    let rows = shape[1], cols = shape[2]
    var values = [Float](repeating: 0, count: rows * cols)
    for r in 0..<rows { for c in 0..<cols {
        let index = r * strides[1] + c * strides[2]
        if array.dataType == .float16 { values[r * cols + c] = Float(Float16(bitPattern: array.dataPointer.assumingMemoryBound(to: UInt16.self)[index])) }
        else { values[r * cols + c] = array.dataPointer.assumingMemoryBound(to: Float.self)[index] }
    } }
    return values
}
func array(_ shape: [Int]) throws -> MLMultiArray { try MLMultiArray(shape: shape.map(NSNumber.init(value:)), dataType: .float32) }

func splitPredict(model: MLModel, projection: [Float], chunk: [Float], validMel: Int, state: State) throws -> (emb: [Float], encLen: Int, pred: [Float], hires: [Float]) {
    let encLen = (validMel + 7) / 8
    let embCapacity = chunkEnc * encDims
    var embeddings = [Float](repeating: 0, count: embCapacity)
    chunk.withUnsafeBufferPointer { src in embeddings.withUnsafeMutableBufferPointer { dst in projection.withUnsafeBufferPointer { proj in
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, Int32(chunkEnc), Int32(encDims), 1024, 1, src.baseAddress!, 1024, proj.baseAddress!, Int32(encDims), 0, dst.baseAddress!, Int32(encDims))
    } } }
    let packed = try array([1, packedT, encDims])
    let p = packed.dataPointer.assumingMemoryBound(to: Float.self)
    p.initialize(repeating: 0, count: packedT * encDims)
    let validCount = state.cacheLen + state.fifoLen + encLen
    var pos = 0
    for (buf, count) in [(state.cache, state.cacheLen), (state.fifo, state.fifoLen), (embeddings, encLen)] {
        if count > 0 { buf.withUnsafeBufferPointer { p.advanced(by: pos * encDims).update(from: $0.baseAddress!, count: count * encDims) } }
        pos += count
    }
    let names = Set(model.modelDescription.inputDescriptionsByName.keys)
    var features: [String: MLFeatureValue] = ["packed": MLFeatureValue(multiArray: packed)]
    if names == Set(["packed", "lengths"]) {
        let lengths = try MLMultiArray(shape: [1], dataType: .int32)
        lengths[0] = NSNumber(value: validCount)
        features["lengths"] = MLFeatureValue(multiArray: lengths)
    } else if names == Set(["packed", "attn_bias", "output_mask"]) {
        let bias = try array([1, 1, 1, packedT]), mask = try array([1, packedT, 1])
        let b = bias.dataPointer.assumingMemoryBound(to: Float.self)
        let m = mask.dataPointer.assumingMemoryBound(to: Float.self)
        b.update(repeating: 0, count: validCount)
        b.advanced(by: validCount).update(repeating: -30000, count: packedT - validCount)
        m.update(repeating: 1, count: validCount)
        m.advanced(by: validCount).update(repeating: 0, count: packedT - validCount)
        features["attn_bias"] = MLFeatureValue(multiArray: bias)
        features["output_mask"] = MLFeatureValue(multiArray: mask)
    } else {
        throw NSError(domain: "NemotronHost", code: 6, userInfo: [NSLocalizedDescriptionKey: "Unsupported CoreML inputs: \(names.sorted())"])
    }
    let input = try MLDictionaryFeatureProvider(dictionary: features)
    let output = try model.prediction(from: input)
    guard let pred = output.featureValue(for: "speaker_preds")?.multiArrayValue, let hires = output.featureValue(for: "speaker_preds_10ms")?.multiArrayValue else { throw NSError(domain: "NemotronHost", code: 5, userInfo: [NSLocalizedDescriptionKey: "Missing speaker outputs"]) }
    return (embeddings, encLen, floatValues(pred), floatValues(hires))
}

func compressCache(_ state: inout State, addEmb: [Float], addPred: [Float], n: Int, silence: [Float]) {
    // NeMo SortformerModules._compress_spkcache constants from model config.
    let perSpeaker = cacheCap / speakers - 1
    let strongK = Int(Float(perSpeaker) * 0.75), weakK = Int(Float(perSpeaker) * 1.5), minPositive = Int(Float(perSpeaker) * 0.5)
    var scores = [Float](repeating: -.infinity, count: n * speakers)
    var positiveCounts = [Int](repeating: 0, count: speakers)
    let threshold: Float = 0.25
    // First pass counts positive-scored active frames per speaker.
    for f in 0..<n { for s in 0..<speakers {
        let p = addPred[f * speakers + s]
        if p > 0.5 {
            var sum: Float = 0
            for k in 0..<speakers { sum += log(max(1 - addPred[f * speakers + k], threshold)) }
            let score = log(max(p, threshold)) - log(max(1 - p, threshold)) + sum + log(2.0)
            if score > 0 { positiveCounts[s] += 1 }
        }
    } }
    // NeMo log prediction score and non-speech / low-score masking.
    for f in 0..<n { for s in 0..<speakers {
        let p = addPred[f * speakers + s]
        var sum: Float = 0
        for k in 0..<speakers { sum += log(max(1 - addPred[f * speakers + k], threshold)) }
        var score = log(max(p, threshold)) - log(max(1 - p, threshold)) + sum + log(2.0)
        if p <= 0.5 || (score <= 0 && positiveCounts[s] >= minPositive) { score = -.infinity }
        if f >= cacheCap && score != -.infinity { score += 0.05 }
        scores[f * speakers + s] = score
    } }
    // Per-speaker strongest/weakest boosts (add log(2) * scale to top-k finite scores).
    for s in 0..<speakers {
        let ranked = (0..<n).filter { scores[$0 * speakers + s] != -.infinity }.sorted { scores[$0 * speakers + s] > scores[$1 * speakers + s] }
        for f in ranked.prefix(strongK) { scores[f * speakers + s] += 2 * log(2.0) }
        for f in ranked.prefix(weakK) { scores[f * speakers + s] += log(2.0) }
    }
    // Include eight guaranteed silence slots, then preserve chronological order of top scores.
    var candidates: [(Float, Int, Int)] = []
    candidates.reserveCapacity(n * speakers + speakers)
    for f in 0..<n { for s in 0..<speakers { let score = scores[f * speakers + s]; let key = score == -.infinity ? Int.max : s * (n + speakers) + f; candidates.append((score, key, f)) } }
    for s in 0..<speakers { candidates.append((Float.infinity, s * (n + speakers) + n, -1)) }
    candidates.sort { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 > $1.0 }
    let chosen = candidates.prefix(cacheCap).sorted { $0.1 < $1.1 }
    var cache = [Float](repeating: 0, count: cacheCap * encDims), preds = [Float](repeating: 0, count: cacheCap * speakers)
    for (i, item) in chosen.enumerated() {
        if item.2 < 0 || item.0 == -.infinity {
            // NeMo uses maxIndex sentinel for missing finite-score entries; after the
            // order-preserving sort those disabled fillers become learned silence frames.
            cache.replaceSubrange((i * encDims)..<((i + 1) * encDims), with: silence)
        } else {
            cache.replaceSubrange((i * encDims)..<((i + 1) * encDims), with: addEmb[(item.2 * encDims)..<((item.2 + 1) * encDims)])
            preds.replaceSubrange((i * speakers)..<((i + 1) * speakers), with: addPred[(item.2 * speakers)..<((item.2 + 1) * speakers)])
        }
    }
    state.cache = cache; state.cachePred = preds; state.cacheLen = cacheCap; state.cacheCompressed = true
}

func update(_ state: inout State, embeddings: [Float], encLen: Int, predictions: [Float], hires: [Float], coreCount: Int, silence: [Float]) -> [Float] {
    let chunkN = min(encLen, coreCount)
    let predChunkOffset = (state.cacheLen + state.fifoLen) * speakers
    let resultStart = (state.cacheLen + state.fifoLen) * 8 * speakers
    let output = Array(hires[resultStart..<(resultStart + chunkN * 8 * speakers)])
    let total = state.fifoLen + chunkN
    let pop = total > fifoCap ? min(total, max(updatePeriod, total - fifoCap)) : (chunkN == 0 ? state.fifoLen : 0)
    var combinedEmb = Array(state.fifo[0..<(state.fifoLen * encDims)])
    combinedEmb.append(contentsOf: embeddings[0..<(chunkN * encDims)])
    var combinedPred = Array(predictions[(state.cacheLen * speakers)..<((state.cacheLen + state.fifoLen) * speakers)])
    combinedPred.append(contentsOf: predictions[predChunkOffset..<(predChunkOffset + chunkN * speakers)])
    let poppedEmb = Array(combinedEmb[0..<(pop * encDims)]), poppedPred = Array(combinedPred[0..<(pop * speakers)])
    let remainEmb = Array(combinedEmb[(pop * encDims)..<combinedEmb.count]), remainPred = Array(combinedPred[(pop * speakers)..<combinedPred.count])
    state.fifo = [Float](repeating: 0, count: fifoCap * encDims); state.fifo.replaceSubrange(0..<remainEmb.count, with: remainEmb)
    state.fifoPred = [Float](repeating: 0, count: fifoCap * speakers); state.fifoPred.replaceSubrange(0..<remainPred.count, with: remainPred); state.fifoLen = remainEmb.count / encDims
    if pop > 0 {
        let updated = state.cacheLen + pop
        if updated > cacheCap {
            var candidateEmb = Array(state.cache[0..<(state.cacheLen * encDims)]); candidateEmb.append(contentsOf: poppedEmb)
            var candidatePred = state.cacheCompressed ? Array(state.cachePred[0..<(state.cacheLen * speakers)]) : Array(predictions[0..<(state.cacheLen * speakers)])
            candidatePred.append(contentsOf: poppedPred)
            compressCache(&state, addEmb: candidateEmb, addPred: candidatePred, n: updated, silence: silence)
        } else {
            state.cache.replaceSubrange((state.cacheLen * encDims)..<(updated * encDims), with: poppedEmb)
            state.cachePred.replaceSubrange((state.cacheLen * speakers)..<(updated * speakers), with: poppedPred)
            state.cacheLen = updated
        }
    }
    return output
}

func segments(_ probs: [Float], frames: Int, meeting: String, threshold: Float = 0.5) -> [String] {
    var rows: [String] = []
    for speaker in 0..<speakers {
        var start: Int?
        for frame in 0...frames {
            let active = frame < frames && probs[frame * speakers + speaker] > threshold
            if active && start == nil { start = frame }
            else if !active, let begin = start {
                if frame - begin >= 20 {
                    rows.append(String(format: "SPEAKER %@ 1 %.3f %.3f <NA> <NA> S%d <NA> <NA>", meeting, Double(begin) * 0.01, Double(frame - begin) * 0.01, speaker))
                }
                start = nil
            }
        }
    }
    return rows.sorted { a, b in
        let aa = a.split(separator: " "), bb = b.split(separator: " ")
        return (Double(aa[3]) ?? 0) < (Double(bb[3]) ?? 0)
    }
}

func runFile(_ input: URL, model: MLModel, projection: [Float], silence: [Float], output: URL) throws {
    let fileStart = Date()
    let decodeStart = Date()
    let audio = try readAudio16k(input)
    let decodeSeconds = Date().timeIntervalSince(decodeStart)
    let melStart = Date()
    let mel = makeMels(audio), totalFrames = mel.count / melBins
    let melSeconds = Date().timeIntervalSince(melStart)
    if let dumpPath = ProcessInfo.processInfo.environment["DUMP_MEL_PATH"] {
        try Data(bytes: mel, count: mel.count * MemoryLayout<Float>.size).write(to: URL(fileURLWithPath: dumpPath))
    }
    var state = State(), all = [Float](); all.reserveCapacity(totalFrames * speakers)
    let inferenceStart = Date()
    var start = 0
    while start < totalFrames {
        let coreEnd = min(start + coreEnc * 8, totalFrames)
        let rightEnd = min(coreEnd + rightEnc * 8, totalFrames)
        let frameCount = rightEnd - start
        var chunk = Array(mel[(start * melBins)..<(rightEnd * melBins)])
        chunk.append(contentsOf: repeatElement(0, count: (chunkEnc * 8 - frameCount) * melBins))
        let encValid = (frameCount + 7) / 8
        let right = (rightEnd - coreEnd + 7) / 8
        let result = try splitPredict(model: model, projection: projection, chunk: chunk, validMel: frameCount, state: state)
        let coreCount = max(0, min(encValid, (coreEnd - start + 7) / 8))
        let output = update(&state, embeddings: result.emb, encLen: result.encLen, predictions: result.pred, hires: result.hires, coreCount: coreCount, silence: silence)
        _ = right
        all.append(contentsOf: output)
        start = coreEnd
    }
    // Flush any trailing FIFO into speaker cache per NeMo streaming update semantics.
    if state.fifoLen > 0 {
        // A zero-core model step is unnecessary for final RTTM; these frames were already emitted.
        state.fifoLen = 0
    }
    let inferenceSeconds = Date().timeIntervalSince(inferenceStart)
    let keep = min(totalFrames, all.count / speakers)
    let lines = segments(Array(all.prefix(keep * speakers)), frames: keep, meeting: input.deletingPathExtension().lastPathComponent)
    try (lines.joined(separator: "\n") + "\n").write(to: output, atomically: true, encoding: .utf8)
    let totalSeconds = Date().timeIntervalSince(fileStart)
    let duration = Double(audio.count) / 16_000
    print(String(format: "file=%@ duration_s=%.3f samples16k=%d mel_frames=%d chunks=%d turns=%d decode_s=%.3f mel_s=%.3f infer_s=%.3f file_wall_s=%.3f rtf_infer=%.5f rtf_wall=%.5f rttm=%@", input.lastPathComponent, duration, audio.count, totalFrames, (totalFrames + coreEnc * 8 - 1) / (coreEnc * 8), lines.count, decodeSeconds, melSeconds, inferenceSeconds, totalSeconds, inferenceSeconds / duration, totalSeconds / duration, output.path))
}

@main struct Main {
    static func main() async throws {
        guard CommandLine.arguments.count >= 4 else { fputs("usage: host <compiled-model.mlmodelc> <assets-dir> <wav> [wav ...]\n", stderr); exit(2) }
        let modelURL = URL(fileURLWithPath: CommandLine.arguments[1]), assets = URL(fileURLWithPath: CommandLine.arguments[2])
        let config = MLModelConfiguration(); config.computeUnits = .cpuAndNeuralEngine
        let loadStart = Date()
        let model = try MLModel(contentsOf: modelURL, configuration: config)
        print(String(format: "model_load_s=%.3f compute_units=CPU_AND_NE configuration=CoreML", Date().timeIntervalSince(loadStart)))
        let projData = try Data(contentsOf: assets.appendingPathComponent("pre_encode_proj_t.bin")), silenceData = try Data(contentsOf: assets.appendingPathComponent("learnable_sil_emb.bin"))
        let projection = projData.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }, silence = silenceData.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        guard projection.count == 1024 * 512, silence.count == 512 else { fatalError("unexpected host asset shape") }
        let outputDir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["OUT_DIR"] ?? "/tmp/nemotron-coreml-out", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        for path in CommandLine.arguments.dropFirst(3) {
            let input = URL(fileURLWithPath: path), out = outputDir.appendingPathComponent(input.deletingPathExtension().lastPathComponent + ".rttm")
            try runFile(input, model: model, projection: projection, silence: silence, output: out)
        }
    }
}
