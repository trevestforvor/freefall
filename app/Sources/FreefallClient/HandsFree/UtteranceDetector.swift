import Foundation

/// One classifier per session. Input is a 20 ms frame of mono 24 kHz PCM.
protocol SpeechClassifier {
    mutating func isSpeech(_ frame: [Int16]) -> Bool
}

/// A local energy gate. It can detect a sustained rise in volume, not who spoke.
struct EnergyGate: SpeechClassifier {
    private var floor = 0.002
    private var voiced = false

    mutating func isSpeech(_ frame: [Int16]) -> Bool {
        let rms = AudioLevel.rms(frame)
        let threshold = max(0.008, 3 * floor)
        voiced = rms >= threshold * (voiced ? 0.65 : 1.0)
        if !voiced {
            // Adapt slowly to room noise without training on the person's voice.
            floor += 0.035 * (rms - floor)
        }
        return voiced
    }
}

/// Bound every buffer in samples. Silence, long utterances and pre-roll are
/// measured on the microphone timeline, independent of UI or network latency.
struct UtteranceDetector {
    enum Event: Equatable {
        case began
        case finished(Data)
        case overflow
    }

    private static let frameBytes = 480 * 2
    private static let preRoll = 25          // 500 ms before the first voiced frame
    private static let attack = 3            // 60 ms rejects single spikes
    private static let release = 40          // 800 ms without a partial recognizer
    private static let maximum = 1_500       // 30 s from first speech
    private var classifier: any SpeechClassifier
    private var partial = Data()
    private var history: [Data] = []
    private var recording = Data()
    private var activeFrames = 0
    private var streak = 0
    private var quietFrames = 0
    private var draining = false

    init(classifier: any SpeechClassifier = EnergyGate()) {
        self.classifier = classifier
    }

    mutating func push(_ packet: Data) -> [Event] {
        var events: [Event] = []
        var bytes = packet[...]
        while !bytes.isEmpty {
            let n = min(bytes.count, Self.frameBytes - partial.count)
            partial.append(bytes.prefix(n))
            bytes = bytes.dropFirst(n)
            guard partial.count == Self.frameBytes else { break }
            let frame = partial
            partial = Data()
            if let event = accept(frame) { events.append(event) }
        }
        return events
    }

    private mutating func accept(_ frame: Data) -> Event? {
        let samples = frame.withUnsafeBytes { raw in
            stride(from: 0, to: raw.count, by: 2).map {
                Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0, as: Int16.self))
            }
        }
        let voiced = classifier.isSpeech(samples)
        if draining {
            // A tail of an overlong instruction cannot become a new instruction.
            quietFrames = voiced ? 0 : quietFrames + 1
            if quietFrames >= Self.release {
                draining = false
                quietFrames = 0
            }
            return nil
        }
        if activeFrames == 0 {
            history.append(frame)
            if history.count > Self.preRoll + Self.attack { history.removeFirst() }
            streak = voiced ? streak + 1 : 0
            guard streak == Self.attack else { return nil }
            for buffered in history { recording.append(buffered) }
            history.removeAll(keepingCapacity: true)
            activeFrames = streak
            streak = 0
            return .began
        }
        activeFrames += 1
        if activeFrames > Self.maximum {
            recording = Data()
            activeFrames = 0
            quietFrames = 0
            draining = true
            return .overflow
        }
        recording.append(frame)
        quietFrames = voiced ? 0 : quietFrames + 1
        guard quietFrames >= Self.release else { return nil }
        let utterance = recording
        recording = Data()
        quietFrames = 0
        activeFrames = 0
        return .finished(utterance)
    }
}
