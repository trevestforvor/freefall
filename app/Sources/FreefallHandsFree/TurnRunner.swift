import Foundation

enum Target: String, Codable, CaseIterable {
    case blue, green

    /// Keep all transcripts on the Mac. Only a single supported intent can
    /// reach the test worker, which reconstructs a canonical planner request.
    init?(instruction: String) {
        let words = instruction.lowercased().split(whereSeparator: { !$0.isLetter })
        guard !words.contains(where: { ["not", "never", "stop", "cancel", "ignore", "don"].contains($0) }) else { return nil }
        let colors = words.compactMap { Target(rawValue: String($0)) }
        guard colors.count == 1 else { return nil }
        self = colors[0]
    }
}

struct Suggestion: Decodable, Equatable {
    var color: Target?
    var x: Int?
    var y: Int?
    var command_ms: Int?
    var error: String?

    func matches(_ target: Target, swapped: Bool) -> Bool {
        guard error == nil, color == target, let x, let y, (210...390).contains(y) else { return false }
        let left = (target == .blue) != swapped
        return (left ? 90...410 : 590...910).contains(x)
    }

    var problem: String {
        switch error {
        case "config": return "Check the private Switchboard profile beside the checkout."
        case "auth": return "Switchboard rejected the device credential."
        case "timeout": return "Inference timed out. Try again."
        case "offline", "provider": return "Glimmer is unavailable. Check the Olares connection."
        case "miss", nil: return "Glimmer missed the target. No marker was placed."
        case "invalid": return "The response wasn’t one valid target. Try again."
        default: return "Check the checkout and its Python environment."
        }
    }
}

@MainActor protocol TurnWorker: AnyObject {
    func run(target: Target, swapped: Bool, completion: @escaping @MainActor (Suggestion) -> Void) throws
    func cancel()
}

/// One child per turn. The termination callback is the cancellation receipt.
/// Stdin has no microphone, and stdout contains only a bounded result record.
@MainActor final class PythonTurn: TurnWorker {
    private let process = Process()
    private let root: URL?
    private var timeout: Task<Void, Never>?

    init(root: URL? = nil) {
        self.root = root ?? (Bundle.main.object(forInfoDictionaryKey: "HandsFreeCheckout") as? String)
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    func run(target: Target, swapped: Bool, completion: @escaping @MainActor (Suggestion) -> Void) throws {
        guard let root else { throw CocoaError(.fileNoSuchFile) }
        let output = Pipe()
        process.executableURL = root.appendingPathComponent(".venv/bin/python")
        process.arguments = ["-I", "-m", "freefall.handsfree_turn", target.rawValue, swapped ? "right" : "left"]
        process.currentDirectoryURL = root
        process.environment = [
            "PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(),
            "FREEFALL_HANDSFREE_CONFIG": root.deletingLastPathComponent().appendingPathComponent("HandsFree.local.json").path
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = output
        process.terminationHandler = { [weak self] child in
            var result = Suggestion(error: "worker")
            if child.terminationStatus == 0,
               let data = try? output.fileHandleForReading.read(upToCount: 2048),
               let parsed = try? JSONDecoder().decode(Suggestion.self, from: data) {
                result = parsed
            }
            let final = result
            Task { @MainActor in
                self?.timeout?.cancel()
                completion(final)
            }
        }
        try process.run()
        timeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 25_000_000_000)
            guard !Task.isCancelled else { return }
            self?.cancel()
        }
    }

    func cancel() {
        if process.isRunning { process.terminate() }
    }
}

/// A cancelled child can still return a valid response. Check identity before
/// changing the marker. A replacement waits for the previous child's exit.
@MainActor final class TurnRunner: ObservableObject {
    @Published private(set) var message = "Click a color to try Glimmer, or start listening."
    @Published private(set) var marker: Suggestion?
    @Published private(set) var busy = false
    @Published private(set) var swapped = false
    private let makeWorker: @MainActor () -> any TurnWorker
    private var active: (id: UUID, worker: any TurnWorker)?
    private var valid: UUID?
    private var queued: Target?
    private var lastGoal: Target?
    private var drainTimedOut = false
    private var drainDeadline: Task<Void, Never>?

    init(makeWorker: @escaping @MainActor () -> any TurnWorker = { PythonTurn() }) {
        self.makeWorker = makeWorker
    }

    func speechBegan() {
        interrupt()
        message = "Listening for a color…"
    }

    func unaddressed() {
        message = "I heard speech. Try “Freefall, point to blue” or “Click on the green button.”"
    }

    func recognize(_ text: String, correction: Bool) {
        guard !correction || lastGoal != nil else {
            message = "Start a task with “Freefall” before correcting it."
            return
        }
        guard let target = Target(instruction: text) else {
            message = "Say one color. Try “Freefall, point to blue.”"
            return
        }
        request(target)
    }

    func request(_ target: Target) {
        interrupt()
        guard !drainTimedOut else {
            message = "Worker is still stopping. Retry after it exits."
            return
        }
        lastGoal = target
        guard active == nil else {
            queued = target
            message = "Waiting for the previous request to stop…"
            return
        }
        start(target)
    }

    private func start(_ target: Target) {
        let id = UUID()
        let worker = makeWorker()
        valid = id
        active = (id, worker)
        busy = true
        message = "Glimmer is locating the \(target.rawValue) button…"
        do {
            try worker.run(target: target, swapped: swapped) { [weak self] reply in
                self?.finish(id, target: target, reply: reply)
            }
        } catch {
            finish(id, target: target, reply: Suggestion(error: "worker"))
        }
    }

    private func finish(_ id: UUID, target: Target, reply: Suggestion) {
        guard active?.id == id else { return }
        drainDeadline?.cancel()
        drainDeadline = nil
        drainTimedOut = false
        active = nil
        busy = false
        if valid == id {
            valid = nil
            if reply.matches(target, swapped: swapped) {
                marker = reply
                message = "Located \(target.rawValue) · Model response \(reply.command_ms ?? 0) ms · No click sent"
            } else { message = reply.problem }
        }
        if let next = queued {
            queued = nil
            start(next)
        }
    }

    private func interrupt() {
        marker = nil
        queued = nil
        valid = nil
        guard let current = active, drainDeadline == nil else { return }
        drainDeadline = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, let self, self.active?.id == current.id else { return }
            self.drainTimedOut = true
            self.queued = nil
            self.lastGoal = nil
            self.message = "Worker is still stopping. Retry after it exits."
        }
        current.worker.cancel()
    }

    func stop(_ reason: String = "Stopped") {
        interrupt()
        lastGoal = nil
        message = reason
    }

    func flip() {
        stop("Positions changed. Choose a target.")
        swapped.toggle()
    }
}
