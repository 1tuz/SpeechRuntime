import Foundation

/// Reads stdin line by line on a dedicated thread.
///
/// `FileHandle.bytes.lines` is deliberately avoided: on pipes it can hold a
/// complete line for tens of seconds because it waits for large reads.
/// `availableData` returns as soon as the pipe delivers bytes.
final class LineReader {

    private let handle: FileHandle
    private let onLine: (String) -> Void
    private let onEOF: () -> Void

    init(handle: FileHandle, onLine: @escaping (String) -> Void, onEOF: @escaping () -> Void) {
        self.handle = handle
        self.onLine = onLine
        self.onEOF = onEOF
    }

    func start() {
        let thread = Thread { [weak self] in
            self?.run()
        }
        thread.name = "sr-enhance.stdin"
        thread.start()
    }

    private func run() {
        var buffer = Data()
        while true {
            var reachedEOF = false
            autoreleasepool {
                let chunk = handle.availableData
                if chunk.isEmpty {
                    reachedEOF = true
                    return
                }
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: buffer.startIndex..<newline)
                    buffer.removeSubrange(buffer.startIndex...newline)
                    var line = String(decoding: lineData, as: UTF8.self)
                    if line.hasSuffix("\r") {
                        line.removeLast()
                    }
                    onLine(line)
                }
            }
            if reachedEOF {
                // A trailing line without a newline is still a request.
                if !buffer.isEmpty {
                    onLine(String(decoding: buffer, as: UTF8.self))
                    buffer.removeAll()
                }
                onEOF()
                return
            }
        }
    }
}

/// Serialises whole-line writes onto the protocol channel.
final class LineWriter {

    private let handle: FileHandle
    private let lock = NSLock()

    init(handle: FileHandle) {
        self.handle = handle
    }

    func write(line: String) {
        lock.lock()
        defer { lock.unlock() }
        do {
            try handle.write(contentsOf: Data((line + "\n").utf8))
        } catch {
            // The protocol channel is broken; the only honest move is to
            // complain on stderr and drop the reply.
            fputs("sr-enhance: protocol write failed: \(error)\n", stderr)
        }
    }
}
