import AVFoundation
import Foundation
import Testing
@testable import FreefallClient

/// Opt in with FREEFALL_HANDSFREE_TEST_ROOT pointing to a checkout and
/// FREEFALL_HANDSFREE_TEST_WAV_DIR to two synthesized 16 kHz mono fixtures.
/// No microphone, screen capture or desktop input.
@Suite struct HandsFreePhononTests {
    static var fixtures: String? {
        ProcessInfo.processInfo.environment["FREEFALL_HANDSFREE_TEST_WAV_DIR"]
    }

    static var root: String? {
        ProcessInfo.processInfo.environment["FREEFALL_HANDSFREE_TEST_ROOT"]
    }

    @MainActor @Test(.enabled(if: HandsFreePhononTests.root?.isEmpty == false))
    func bundledDetectorIsHealthy() async throws {
        let root = URL(fileURLWithPath: try #require(Self.root), isDirectory: true)
        try await HandsFreeController.checkSilero(checkout: root)
    }

    @MainActor @Test(.enabled(if: HandsFreePhononTests.root?.isEmpty == false && HandsFreePhononTests.fixtures?.isEmpty == false))
    func overflowDisarmsAndResetCancelsQueuedClassification() async throws {
        let root = URL(fileURLWithPath: try #require(Self.root), isDirectory: true)
        let controller = HandsFreeController(checkout: root)
        defer { controller.reset() }
        var failures = 0
        controller.onError = { _ in failures += 1 }
        controller.onCommand = { _ in Issue.record("Discarded audio started an action") }
        try await controller.checkHealth()
        controller.push(Data(repeating: 0, count: 48_002))
        #expect(failures == 1)
        controller.push(Data(repeating: 0, count: 1_920))
        #expect(!controller.isClassifying)
        try await controller.checkHealth()
        controller.push(Data(repeating: 0, count: 1_920))
        #expect(controller.isClassifying)
        controller.reset()
        #expect(!controller.isClassifying)
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(failures == 1)
    }

    @MainActor @Test(.enabled(if: HandsFreePhononTests.fixtures?.isEmpty == false && HandsFreePhononTests.root?.isEmpty == false))
    func phononHearsACommandThenACorrection() async throws {
        let directory = URL(fileURLWithPath: try #require(Self.fixtures), isDirectory: true)
        let root = URL(fileURLWithPath: try #require(Self.root), isDirectory: true)
        let controller = HandsFreeController(checkout: root)
        var commands: [String] = [], corrections: [String] = []
        var began = 0, completed = 0
        controller.onSpeechStart = { began += 1 }
        controller.onCommand = { commands.append($0.lowercased()) }
        controller.onCorrection = { corrections.append($0.lowercased()) }
        controller.onBusy = { if !$0 { completed += 1 } }
        controller.onError = { message in Issue.record("Local speech failed. \(message)") }
        controller.onStop = { Issue.record("Unexpected Stop") }
        defer { controller.reset() }
        try await controller.checkHealth()

        for (offset, name) in ["green.wav", "blue.wav"].enumerated() {
            let file = try AVAudioFile(forReading: directory.appendingPathComponent(name))
            let format = file.processingFormat
            try #require(format.sampleRate == 16_000 && format.channelCount == 1)
            try #require(file.length > 0 && file.length < 16_000 * 15)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: buffer)
            let converter = try #require(PCMConverter(from: format))
            let samples = converter.convert(buffer)
            try #require(!samples.isEmpty)
            var chunker = PCMChunker()
            for chunk in chunker.push(samples + Array(repeating: Int16(0), count: 48_000)) {
                controller.push(chunk)
                while controller.isClassifying { try await Task.sleep(nanoseconds: 1_000_000) }
            }
            if let tail = chunker.flush() { controller.push(tail) }
            try #require(began == offset + 1)
            for _ in 0..<1_000 where completed <= offset {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            try #require(completed == offset + 1)
        }
        #expect(commands.count == 1 && commands.first?.contains("green") == true)
        #expect(corrections.count == 1 && corrections.first?.contains("blue") == true)
    }
}
