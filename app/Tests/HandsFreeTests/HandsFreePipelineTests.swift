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

/// Feed only external synthesized fixtures. No capture or mic permission.
final class NoCapture: MicrophoneStreaming {
    var onChunk: ((Data) -> Void)?
    var onLevel: ((Double) -> Void)?
    var deviceID: UInt32?
    func start() throws { Issue.record("The fixture test must never start a microphone") }
    func stop() {}
}

@Suite(.serialized) struct HandsFreePipelineTests {
    static var enabled: Bool {
        let env = ProcessInfo.processInfo.environment
        return ["FREEFALL_HANDSFREE_TEST_ROOT", "FREEFALL_HANDSFREE_TEST_WAV_DIR"]
            .allSatisfy { env[$0]?.isEmpty == false }
    }

    func packets(_ url: URL) throws -> [Data] {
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
        var packets = chunker.push(samples + Array(repeating: Int16(0), count: 48_000))
        if let tail = chunker.flush() { packets.append(tail) }
        return packets
    }

    @MainActor private func waitFor(_ condition: () -> Bool, runner: TurnRunner) async throws {
        let deadline = ContinuousClock.now + .seconds(36)
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 1_000_000)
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
        let session = VoiceSession(runner: runner, mic: NoCapture(), checkout: root)
        defer { session.disarm() }
        try await session.controller.checkHealth()
        func feed(_ packets: [Data]) async throws {
            for data in packets {
                session.controller.push(data)
                try await waitFor({ !session.controller.isClassifying }, runner: runner)
            }
        }
        try await feed(green)
        try await waitFor({ !turns.isEmpty }, runner: runner)
        try #require(turns.count == 1 && turns[0].target == .green)
        // Start the correction while the first worker is allowed to be in flight.
        // If green already completed, its marker must disappear on speech onset.
        try await feed(blue)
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

    /// The actual Guide path from synthesized speech to the private worker and
    /// ClientSession renderer. A generated two-button image stands in for the
    /// selected window. Never read a real screen or request TCC permissions.
    @MainActor @Test(.enabled(if: HandsFreePipelineTests.enabled))
    func sileroToPhononToDesktopGuide() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: try #require(env["FREEFALL_HANDSFREE_TEST_ROOT"]), isDirectory: true)
        let wav = URL(fileURLWithPath: try #require(env["FREEFALL_HANDSFREE_TEST_WAV_DIR"]), isDirectory: true)
        let surface = GuideTestSurface()
        var last: GuideReply?
        var prior = false
        var requests = 0
        let guide = DesktopGuide(capture: surface.source(), showsOverlay: false) { request in
            requests += 1
            prior = request.previous != nil
            let result = await GuideWorker(root: root).run(request)
            if !Task.isCancelled { last = result }
            return result
        }
        let runner = TurnRunner()
        let session = VoiceSession(runner: runner, mic: NoCapture(), checkout: root, guide: guide)
        session.mode = .guide
        defer { session.disarm() }
        try await session.controller.checkHealth()
        guide.begin(surface.target)
        try #require(guide.checkFocus())
        for (index, filename) in ["green.wav", "blue.wav"].enumerated() {
            for data in try packets(wav.appendingPathComponent(filename)) {
                session.controller.push(data)
                try await waitFor({ !session.controller.isClassifying }, runner: runner)
            }
            try await waitFor({ requests > index }, runner: runner)
        }
        try await waitFor({ !guide.busy }, runner: runner)
        try #require(requests == 2 && prior && surface.captures == 2)
        let result = try #require(last)
        try #require(result.error == nil, "Guide failed with \(result.error ?? "unknown")")
        #expect((90...410).contains(result.x ?? -1) && (210...390).contains(result.y ?? -1))
        #expect(guide.status.contains("pointing"))
    }

    /// Exercise the production Actions visual request and local gate. Only
    /// generated pixels reach the model. No desktop, tap or executor is used.
    @MainActor @Test(.enabled(if: HandsFreePipelineTests.enabled))
    func visualActionUsesGlimmerOnlyAsALocationHint() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: try #require(env["FREEFALL_HANDSFREE_TEST_ROOT"]), isDirectory: true)
        let surface = GuideTestSurface()
        let capture = surface.source()
        let frame = try await capture.capture(surface.target)
        var services = ActionServices.local(checkout: root)
        services.resolve = { intent, _, _, meta, context in
            try #require(intent == .click("blue button") && meta.jpeg.isEmpty)
            let point = try #require(context.hint)
            let pixel = try #require(meta.mapping.toShot(point.x, point.y))
            try #require((90...410).contains(pixel.x) && (210...390).contains(pixel.y))
            return ResolvedAction(point: point, label: "Search button") { _, _ in
                Issue.record("A model hint must never authorize a click")
                return 0
            }
        }
        let proposal = try await services.prepare(.click("blue button"), target: surface.target,
                                                  capture: capture, frame: frame)
        #expect(proposal.label == "Search button" && surface.captures == 1)
    }
}
