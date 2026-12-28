/// Keep only a rolling eight-second excerpt of 16 kHz microphone audio.
struct DraftWindow {
    private var samples: [Float] = []
    private var sinceRequest = 0

    mutating func append(_ packet: [Float], busy: Bool) -> [Float]? {
        samples.append(contentsOf: packet)
        sinceRequest += packet.count
        if samples.count > 128_000 { samples.removeFirst(samples.count - 128_000) }
        guard !busy, sinceRequest >= 32_000 else { return nil }
        sinceRequest = 0
        guard samples.suffix(32_000).contains(where: { abs($0) > 0.01 }) else { return nil }
        return samples
    }
}
