import AVFoundation
import Foundation
import Testing
@testable import FreefallClient

/// Opt in with FREEFALL_HANDSFREE_TEST_WAV_DIR pointing to two synthesized
/// 16 kHz mono fixtures. No microphone, screen capture or desktop input.
@Suite struct HandsFreePhononTests {
    static var fixtures: String? {
        ProcessInfo.processInfo.environment["FREEFALL_HANDSFREE_TEST_WAV_DIR"]
    }

    @MainActor @Test(.enabled(if: HandsFreePhononTests.fixtures?.isEmpty == false))
    func phononHearsACommandThenACorrection() async throws {
        let directory = URL(fileURLWithPath: try #require(Self.fixtures), isDirectory: true)
        let controller = HandsFreeController()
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
            for chunk in chunker.push(samples + Array(repeating: Int16(0), count: 24_000)) {
                controller.push(chunk)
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
