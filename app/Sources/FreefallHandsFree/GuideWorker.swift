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

struct ActionGateRequest: Encodable, Sendable {
    let kind, text, label: String
    let x, y, width, height: Int

    init?(_ intent: ScopedIntent, label: String, point: CGPoint, frame: CapturedFrame) {
        guard let pixel = frame.mapping.toShot(point.x, point.y) else { return nil }
        let step = SequenceCheck.Step(intent)
        if case .scroll = intent, step.text != label { return nil }
        kind = step.kind
        text = step.text
        self.label = label
        x = pixel.x
        y = pixel.y
        width = frame.width
        height = frame.height
    }
}

private struct SequenceCheck: Encodable, Sendable {
    struct Step: Encodable, Sendable {
        let kind, text: String

        init(_ intent: ScopedIntent) {
            switch intent {
            case .click(let name): kind = "click"; text = name
            case .type(let literal): kind = "type"; text = literal
            case .scroll(let direction): kind = "scroll"; text = direction.label
            }
        }
    }
    let steps: [Step]
}

private struct PreflightReply: Decodable, Sendable {
    let ready: Bool
}

private struct GateDecision: Decodable, Sendable {
    let ok: Bool
    var error: String?
}

/// Each worker serves exactly one request. Cancellation waits for its exit.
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
        await exchange(request, module: "freefall.handsfree_guide", failure: GuideReply(error: "worker"),
                       timeout: GuideReply(error: "timeout"))
    }

    func plan(_ request: GoalRequest) async -> GoalReply {
        await exchange(request, module: "freefall.handsfree_goal", failure: GoalReply(error: "worker"),
                       timeout: GoalReply(error: "timeout"))
    }

    // Screen the entire request before the first capture. A ready reply
    // cannot authorize any action. Each resolved target still needs its own gate.
    func preflight(_ intents: [ScopedIntent]) async -> Bool {
        let request = SequenceCheck(steps: intents.map(SequenceCheck.Step.init))
        let deny = PreflightReply(ready: false)
        let reply = await exchange(request, module: "freefall.handsfree_action_gate", failure: deny, timeout: deny)
        return !Task.isCancelled && reply.ready
    }

    func allowsReview(_ request: ActionGateRequest) async -> Bool {
        let deny = GateDecision(ok: false)
        let decision = await exchange(request, module: "freefall.handsfree_action_gate", failure: deny, timeout: deny)
        return !Task.isCancelled && decision.ok && decision.error == nil
    }

    private func exchange<Input: Encodable & Sendable, Output: Decodable & Sendable>(
        _ request: Input, module: String, failure: Output, timeout: Output
    ) async -> Output {
        guard let root, !Task.isCancelled else { return failure }
        let local = module == "freefall.handsfree_action_gate"
        let input = Pipe(), output = Pipe()
        let writer = input.fileHandleForWriting
        // The child can exit while a large frame is still being written.
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { return failure }
        child.executableURL = root.appendingPathComponent(".venv/bin/python")
        child.arguments = ["-I", "-m", module]
        child.currentDirectoryURL = root
        child.environment = local ? ["PATH": "/usr/bin:/bin"] : [
            "PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(),
            "FREEFALL_HANDSFREE_CONFIG": root.deletingLastPathComponent().appendingPathComponent("HandsFree.local.json").path
        ]
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                child.terminationHandler = { process in
                    var reply = failure
                    if process.terminationStatus == 0,
                       let data = try? output.fileHandleForReading.read(upToCount: 4097), data.count <= 4096,
                       let parsed = try? JSONDecoder().decode(Output.self, from: data) {
                        reply = parsed
                    }
                    let final = reply
                    Task { @MainActor [self] in
                        self.timer?.cancel()
                        self.child.terminationHandler = nil
                        continuation.resume(returning: self.timedOut ? timeout : final)
                    }
                }
                do {
                    try Task.checkCancellation()
                    try child.run()
                } catch {
                    child.terminationHandler = nil
                    continuation.resume(returning: failure)
                    return
                }
                timer = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(local ? 5 : 25))
                    guard !Task.isCancelled else { return }
                    self?.timedOut = true
                    self?.terminate()
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { try? writer.close() }
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.withoutEscapingSlashes]
                    if let payload = try? encoder.encode(request), payload.count <= (local ? 16 * 1024 : 4 * 1024 * 1024) {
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
