import Darwin
import Foundation

enum SileroFailure: LocalizedError {
    case unavailable, stalled, overflow

    var errorDescription: String? {
        switch self {
        case .unavailable: return "Local Silero speech detection is unavailable. Check the checkout and its Python environment."
        case .stalled: return "Silero stopped responding. Start listening again."
        case .overflow: return "Speech detection fell behind. Start listening again."
        }
    }
}

/// One isolated helper per armed session. All process setup, pipe I/O and
/// teardown are serialized on this queue, never on the microphone or UI thread.
final class SileroWorker: @unchecked Sendable {
    static let frameBytes = 768 * 2  // 32 ms of the existing 24 kHz PCM16 stream
    private let io = DispatchQueue(label: "freefall.silero", qos: .userInitiated)
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()

    func start(checkout: URL, onExit: @escaping @MainActor () -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            io.async { [self] in
                do {
                    process.executableURL = checkout.appendingPathComponent(".venv/bin/python")
                    process.arguments = ["-I", "-m", "freefall.handsfree_vad"]
                    process.currentDirectoryURL = checkout
                    process.environment = ["PATH": "/usr/bin:/bin", "OPENBLAS_NUM_THREADS": "1"]
                    process.standardInput = input
                    process.standardOutput = output
                    process.standardError = FileHandle.nullDevice
                    process.terminationHandler = { _ in
                        Task { @MainActor in onExit() }
                    }
                    // A worker that exits mid-frame must not signal the host.
                    guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
                        throw SileroFailure.unavailable
                    }
                    try process.run()
                    // 'R' is sent only after the pinned graph runs on silence.
                    guard try receive(timeout: 6_000) == 82 else { throw SileroFailure.unavailable }
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: SileroFailure.unavailable)
                }
            }
        }
    }

    func classify(_ frame: Data) async throws -> Bool {
        try Task.checkCancellation()
        guard frame.count == Self.frameBytes else { throw SileroFailure.unavailable }
        return try await withCheckedThrowingContinuation { continuation in
            io.async { [self] in
                do {
                    try input.fileHandleForWriting.write(contentsOf: frame)
                    switch try receive(timeout: 750) {
                    case 48: continuation.resume(returning: false)
                    case 49: continuation.resume(returning: true)
                    default: throw SileroFailure.unavailable
                    }
                } catch {
                    continuation.resume(throwing: SileroFailure.stalled)
                }
            }
        }
    }

    private func receive(timeout: Int32) throws -> UInt8 {
        let reader = output.fileHandleForReading
        var item = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&item, 1, timeout) > 0, (item.revents & Int16(POLLIN)) != 0,
              let byte = try reader.read(upToCount: 1)?.first else { throw SileroFailure.stalled }
        return byte
    }

    func stop() {
        io.async { [input, output, process] in
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            if process.isRunning { process.terminate() }
        }
    }
}
