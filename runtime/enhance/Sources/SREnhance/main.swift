import Foundation
import SREnhanceCore

// The protocol channel must be saved before anything else runs: from now on
// fd 1 points at stderr, so anything a library (Core ML, FluidAudio) prints
// can never corrupt the request/reply protocol.
let protocolFD = dup(STDOUT_FILENO)
guard protocolFD >= 0 else {
    fputs("sr-enhance: failed to duplicate stdout\n", stderr)
    exit(1)
}
guard dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 else {
    fputs("sr-enhance: failed to redirect stdout to stderr\n", stderr)
    exit(1)
}

guard CommandLine.arguments.count == 1 else {
    fputs("usage: sr-enhance\n", stderr)
    exit(64)
}

/// Prefers the human message of LocalizedError over Swift's default error
/// reflection (which honours CustomStringConvertible descriptions).
func errorMessage(of error: Error) -> String {
    if let localized = error as? LocalizedError, let message = localized.errorDescription {
        return message
    }
    return String(describing: error)
}

let service = Service()
let writer = LineWriter(handle: FileHandle(fileDescriptor: protocolFD, closeOnDealloc: true))

let reader = LineReader(
    handle: FileHandle(fileDescriptor: STDIN_FILENO, closeOnDealloc: false),
    onLine: { line in
        let request: Request
        do {
            request = try Wire.decodeRequest(line)
        } catch {
            writer.write(line: Wire.failure(id: nil, message: errorMessage(of: error)))
            return
        }
        let id = request.id
        Task.detached(priority: .userInitiated) {
            do {
                let ok = try await service.handle(request)
                writer.write(line: Wire.reply(id: id, ok: ok))
            } catch {
                writer.write(line: Wire.failure(id: id, message: errorMessage(of: error)))
            }
        }
    },
    onEOF: {
        exit(0)
    }
)
reader.start()

dispatchMain()
