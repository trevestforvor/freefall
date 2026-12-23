import Darwin
import Foundation
import FreefallClient

struct GuideRequest: Encodable, Sendable {
    let task: String
    let previous: String?
    let jpeg: Data
    let width: Int
    let height: Int

    init(_ task: String, previous: String?, frame: CapturedFrame) {
        self.task = task
        self.previous = previous
        jpeg = frame.jpeg
        width = frame.width
        height = frame.height
    }
}

struct GuideReply: Decodable, Sendable {
    var x: Int?
    var y: Int?
    var answer: String?
    var command_ms: Int?
    var error: String?

    var problem: String {
        switch error {
        case "private": return "Guide withheld a sensitive request or answer."
        case "invalid", nil: return "No usable Guide answer. Try a more specific question."
        default: return Suggestion(error: error).problem
        }
    }
}

/// A single child owns the HTTPS stream. Cancellation waits for its exit.
/// Neither the question nor pixels go in argv, the environment or a temporary file.
@MainActor final class GuideWorker {
    private let child = Process()
    private let root: URL?
    private var timedOut = false
    private var timer: Task<Void, Never>?

    init(root: URL? = nil) {
        self.root = root ?? (Bundle.main.object(forInfoDictionaryKey: "HandsFreeCheckout") as? String)
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    func run(_ request: GuideRequest) async -> GuideReply {
        guard let root, !Task.isCancelled else { return GuideReply(error: "worker") }
        let input = Pipe(), output = Pipe()
        let writer = input.fileHandleForWriting
        // The child can exit while a large frame is still being written.
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { return GuideReply(error: "worker") }
        child.executableURL = root.appendingPathComponent(".venv/bin/python")
        child.arguments = ["-I", "-m", "freefall.handsfree_guide"]
        child.currentDirectoryURL = root
        child.environment = [
            "PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(),
            "FREEFALL_HANDSFREE_CONFIG": root.deletingLastPathComponent().appendingPathComponent("HandsFree.local.json").path
        ]
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                child.terminationHandler = { process in
                    var reply = GuideReply(error: "worker")
                    if process.terminationStatus == 0,
                       let data = try? output.fileHandleForReading.read(upToCount: 4097), data.count <= 4096,
                       let parsed = try? JSONDecoder().decode(GuideReply.self, from: data) {
                        reply = parsed
                    }
                    let final = reply
                    Task { @MainActor [self] in
                        self.timer?.cancel()
                        self.child.terminationHandler = nil
                        continuation.resume(returning: self.timedOut ? GuideReply(error: "timeout") : final)
                    }
                }
                do {
                    try Task.checkCancellation()
                    try child.run()
                } catch {
                    child.terminationHandler = nil
                    continuation.resume(returning: GuideReply(error: "worker"))
                    return
                }
                timer = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(25))
                    guard !Task.isCancelled else { return }
                    self?.timedOut = true
                    self?.terminate()
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { try? writer.close() }
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.withoutEscapingSlashes]
                    if let payload = try? encoder.encode(request), payload.count <= 4 * 1024 * 1024 {
                        try? writer.write(contentsOf: payload)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.terminate() }
        }
    }

    private func terminate() {
        guard child.isRunning else { return }
        child.terminate()
    }
}
