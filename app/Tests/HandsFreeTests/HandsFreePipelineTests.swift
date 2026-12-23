import AVFoundation
import Combine
import Foundation
import FreefallClient
import Testing
@testable import FreefallHandsFree

/// Observe real child processes without giving the test access to their inputs.
@MainActor private final class ObservedTurn: TurnWorker {
    private let child: PythonTurn
    private(set) var target: Target?
    private(set) var cancelled = false
    private(set) var result: Suggestion?

    init(root: URL) { child = PythonTurn(root: root) }

    func run(target: Target, swapped: Bool, completion: @escaping @MainActor (Suggestion) -> Void) throws {
        self.target = target
        try child.run(target: target, swapped: swapped) { [weak self] suggestion in
            self?.result = suggestion
            completion(suggestion)
        }
    }

    func cancel() {
        cancelled = true
        child.cancel()
    }
}

/// Feed only the two external synthesized fixtures. No capture or mic permission.
private final class NoCapture: MicrophoneStreaming {
    var onChunk: ((Data) -> Void)?
    var onLevel: ((Double) -> Void)?
    var deviceID: UInt32?
    func start() throws { Issue.record("The fixture test must never start a microphone") }
    func stop() {}
}

@Suite struct HandsFreePipelineTests {
    static var enabled: Bool {
        let env = ProcessInfo.processInfo.environment
        return ["FREEFALL_HANDSFREE_TEST_ROOT", "FREEFALL_HANDSFREE_TEST_WAV_DIR"]
            .allSatisfy { env[$0]?.isEmpty == false }
    }

    private func packets(_ url: URL) throws -> [Data] {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        try #require(format.sampleRate == 16_000 && format.channelCount == 1)
        try #require(file.length > 0 && file.length < 16_000 * 15)
        let audio = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: audio)
        let converter = try #require(PCMConverter(from: format))
        let samples = converter.convert(audio)
        try #require(!samples.isEmpty)
        var chunker = PCMChunker()
        var packets = chunker.push(samples + Array(repeating: Int16(0), count: 24_000))
        if let tail = chunker.flush() { packets.append(tail) }
        return packets
    }

    @MainActor private func waitFor(_ condition: () -> Bool, runner: TurnRunner) async throws {
        let deadline = ContinuousClock.now + .seconds(36)
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try #require(condition(), "Pipeline timed out. \(runner.message)")
    }

    /// Only the generated practice image and a canonical color prompt reach Olares.
    @MainActor @Test(.enabled(if: HandsFreePipelineTests.enabled))
    func localPhononToOlaresWithCorrection() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: try #require(env["FREEFALL_HANDSFREE_TEST_ROOT"]), isDirectory: true)
        let wav = URL(fileURLWithPath: try #require(env["FREEFALL_HANDSFREE_TEST_WAV_DIR"]), isDirectory: true)
        let green = try packets(wav.appendingPathComponent("green.wav"))
        let blue = try packets(wav.appendingPathComponent("blue.wav"))
        var turns: [ObservedTurn] = []
        let runner = TurnRunner {
            let worker = ObservedTurn(root: root)
            turns.append(worker)
            return worker
        }
        let session = VoiceSession(runner: runner, mic: NoCapture())
        defer { session.disarm() }
        try await session.controller.checkHealth()
        for data in green { session.controller.push(data) }
        try await waitFor({ !turns.isEmpty }, runner: runner)
        try #require(turns.count == 1 && turns[0].target == .green)
        // Start the correction while the first worker is allowed to be in flight.
        // If green already completed, its marker must disappear on speech onset.
        for data in blue { session.controller.push(data) }
        try #require(runner.marker == nil)
        var subsequent: [Target] = []
        let observer = runner.$marker.compactMap { $0?.color }.sink { subsequent.append($0) }
        defer { observer.cancel() }
        try await waitFor({ turns.count >= 2 && !runner.busy }, runner: runner)
        try #require(turns.count == 2)
        #expect(turns[0].result != nil)
        #expect(turns[0].cancelled || turns[0].result?.matches(.green, swapped: runner.swapped) == true)
        #expect(turns[1].target == .blue && !turns[1].cancelled)
        #expect(runner.marker?.matches(.blue, swapped: runner.swapped) == true, "\(runner.message)")
        #expect(subsequent == [.blue])
    }
}
