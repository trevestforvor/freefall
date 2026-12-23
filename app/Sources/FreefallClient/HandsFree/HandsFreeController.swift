import Foundation

enum SpokenIntent: Equatable {
    case stop
    case command(String)
    case correction(String)

    /// Only a final transcript can pass the address gate. Keep the casing and
    /// punctuation of the user's instruction, including quotes around text.
    init?(_ transcript: String) {
        let punctuation = CharacterSet(charactersIn: ",.:;!?–—-").union(.whitespacesAndNewlines)
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        func tail(_ prefix: String, in value: String) -> String? {
            guard value.lowercased().hasPrefix(prefix) else { return nil }
            let remainder = value.dropFirst(prefix.count)
            guard let initial = remainder.unicodeScalars.first, punctuation.contains(initial) else { return nil }
            let result = remainder.drop(while: { $0.unicodeScalars.allSatisfy(punctuation.contains) })
            return result.isEmpty ? nil : String(result)
        }
        let addressed = tail("freefall", in: text) ?? tail("free fall", in: text)
        let instruction = addressed ?? text
        let control = tail("actually", in: instruction) ?? instruction
        let phrase = control.lowercased().components(separatedBy: punctuation)
            .filter { !$0.isEmpty }.joined(separator: " ")
        if ["stop", "stop now", "stop it", "stop that", "please stop", "stop please",
            "cancel", "cancel it", "cancel that", "please cancel", "cancel please",
            "abort", "never mind", "nevermind"].contains(phrase) {
            self = .stop
        } else if tail("actually", in: instruction) != nil {
            self = .correction(instruction)
        } else if let addressed {
            self = .command(addressed)
        } else {
            return nil
        }
    }
}

/// The session owns MicStreamer. Pass its 24 kHz mono PCM16 chunks
/// here on the main actor while armed. No speech service is selected implicitly.
@MainActor
public final class HandsFreeController {
    public var onSpeechStart: (() -> Void)?
    public var onUnaddressed: (() -> Void)?
    /// A Practice-only shortcut. Never give an unaddressed transcript to a
    /// command handler. Only the canonical color can leave the recognizer.
    public var onPracticeColor: ((String) -> Bool)?
    public var onBusy: ((Bool) -> Void)?
    public var onCommand: ((String) -> Void)?
    public var onCorrection: ((String) -> Void)?
    public var onStop: (() -> Void)?
    public var onError: ((String) -> Void)?

    private let recognizer: any HandsFreeTranscribing
    private let checkout: URL?
    private let simulated: Bool
    private var detector: UtteranceDetector
    private var worker: SileroWorker?
    private var queuedPCM = Data()
    private var classification: Task<Void, Never>?
    public var isClassifying: Bool { classification != nil }
    private var armed = false
    private var generation: UInt64 = 0
    private var pending: Task<Void, Never>?

    /// The app always requires the pinned Silero worker. A missing checkout
    /// is a startup error, never a reason to substitute an energy gate.
    public init(checkout: URL? = nil) {
        self.checkout = checkout ?? (Bundle.main.object(forInfoDictionaryKey: "HandsFreeCheckout") as? String)
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        recognizer = PhononTranscriber()
        simulated = false
        detector = UtteranceDetector(windowMs: 32)
    }

    /// Isolated test harness with injected recognition and synchronous frames.
    init(recognizer: any HandsFreeTranscribing) {
        self.recognizer = recognizer
        simulated = true
        detector = UtteranceDetector()
        checkout = nil
    }

    deinit {
        pending?.cancel()
        classification?.cancel()
        worker?.stop()
    }

    public static func checkSilero(checkout: URL) async throws {
        let probe = SileroWorker()
        defer { probe.stop() }
        try await probe.start(checkout: checkout, onExit: {})
    }

    /// Arm only if the intended local service responds. Reset during the
    /// asynchronous check prevents an older check from rearming a stopped mic.
    public func checkHealth() async throws {
        reset()
        let id = generation
        try await recognizer.checkHealth()
        try Task.checkCancellation()
        guard generation == id else { throw CancellationError() }
        if !simulated {
            guard let checkout else { throw SileroFailure.unavailable }
            let helper = SileroWorker()
            worker = helper
            do {
                try await helper.start(checkout: checkout) { [weak self, weak helper] in
                    guard let self, let helper, self.worker === helper, self.armed else { return }
                    self.fail(.unavailable)
                }
                try Task.checkCancellation()
                guard generation == id && worker === helper else { throw CancellationError() }
            } catch {
                if worker === helper { reset() }
                throw error
            }
        }
        armed = true
    }

    public func push(_ pcm: Data) {
        guard armed else { return }
        if simulated {
            for event in detector.push(pcm) where armed { handle(event) }
            return
        }
        // Keep at most one second waiting behind the single in-flight frame.
        // Dropping even one packet could turn a partial request into a command.
        guard pcm.count <= 48_000 - queuedPCM.count else { fail(.overflow); return }
        queuedPCM.append(pcm)
        classifyNext()
    }

    private func classifyNext() {
        guard classification == nil, queuedPCM.count >= SileroWorker.frameBytes, let worker else { return }
        let frame = Data(queuedPCM.prefix(SileroWorker.frameBytes))
        queuedPCM.removeFirst(SileroWorker.frameBytes)
        classification = Task { [weak self] in
            do {
                let voiced = try await worker.classify(frame)
                guard let self, self.worker === worker, self.armed else { return }
                self.classification = nil
                if let event = self.detector.accept(frame, voiced: voiced) { self.handle(event) }
                self.classifyNext()
            } catch {
                guard let self, self.worker === worker else { return }
                self.fail(.stalled)
            }
        }
    }

    private func fail(_ failure: SileroFailure) {
        reset()
        onError?(failure.localizedDescription)
    }

    private func handle(_ event: UtteranceDetector.Event) {
        switch event {
        case .began:
            invalidatePending()
            if armed { onSpeechStart?() }
        case .finished(let recording):
            transcribe(recording)
        case .overflow:
            onError?("That recording was too long. Please repeat a shorter instruction.")
        }
    }

    public func reset() {
        armed = false
        classification?.cancel()
        classification = nil
        queuedPCM = Data()
        worker?.stop()
        worker = nil
        detector = UtteranceDetector(windowMs: simulated ? 20 : 32)
        invalidatePending()
    }

    private func invalidatePending() {
        generation &+= 1
        guard let job = pending else { return }
        pending = nil
        job.cancel()
        onBusy?(false)
    }

    static func practiceColor(_ text: String) -> String? {
        guard text.utf8.count <= 80 else { return nil }
        let words = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard words.range(of: #"^(please )?(click( on)?|point to|find) (the )?(blue|green)( (button|one))?[.!?]?$"#,
                          options: .regularExpression) != nil else { return nil }
        return words.contains("blue") ? "blue" : "green"
    }

    private func transcribe(_ audio: Data) {
        let id = generation
        pending = Task { [weak self, recognizer] in
            let result: Result<String, Error>
            do {
                try Task.checkCancellation()
                result = .success(try await recognizer.transcribe(pcm24: audio))
            } catch {
                result = .failure(error)
            }
            // A cancelled HTTP operation can still finish with valid text.
            guard let self, !Task.isCancelled, self.generation == id else { return }
            self.pending = nil
            self.onBusy?(false)
            guard self.armed, self.generation == id else { return }
            switch result {
            case .success(let text):
                switch SpokenIntent(text) {
                case .stop: self.onStop?()
                case .command(let command): self.onCommand?(command)
                case .correction(let correction): self.onCorrection?(correction)
                case nil:
                    if let color = Self.practiceColor(text), self.onPracticeColor?(color) == true { return }
                    self.onUnaddressed?()
                }
            case .failure(let error):
                self.onError?((error as? PhononError)?.errorDescription
                              ?? "Local transcription failed. Check Phonon and try again.")
            }
        }
        onBusy?(true)
    }
}
