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
        if instruction.trimmingCharacters(in: punctuation).lowercased() == "stop" {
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
    public var onBusy: ((Bool) -> Void)?
    public var onCommand: ((String) -> Void)?
    public var onCorrection: ((String) -> Void)?
    public var onStop: (() -> Void)?
    public var onError: ((String) -> Void)?

    private let recognizer: any HandsFreeTranscribing
    private var detector = UtteranceDetector()
    private var armed = false
    private var generation: UInt64 = 0
    private var pending: Task<Void, Never>?

    public convenience init() { self.init(recognizer: PhononTranscriber()) }

    init(recognizer: any HandsFreeTranscribing) { self.recognizer = recognizer }

    /// Arm only if the intended local service responds. Reset during the
    /// asynchronous check prevents an older check from rearming a stopped mic.
    public func checkHealth() async throws {
        reset()
        let id = generation
        try await recognizer.checkHealth()
        try Task.checkCancellation()
        guard generation == id else { throw CancellationError() }
        armed = true
    }

    public func push(_ pcm: Data) {
        guard armed else { return }
        for event in detector.push(pcm) {
            guard armed else { return }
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
    }

    public func reset() {
        armed = false
        detector = UtteranceDetector()
        invalidatePending()
    }

    private func invalidatePending() {
        generation &+= 1
        guard let job = pending else { return }
        pending = nil
        job.cancel()
        onBusy?(false)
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
                case nil: break
                }
            case .failure(let error):
                self.onError?((error as? PhononError)?.errorDescription
                              ?? "Local transcription failed. Check Phonon and try again.")
            }
        }
        onBusy?(true)
    }
}
