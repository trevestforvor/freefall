import Foundation
import Testing
@testable import FreefallClient

private func frame(_ value: Int16, count: Int = 1) -> Data {
    PCMChunker.littleEndian(Array(repeating: value, count: 480 * count))
}

private let utterance = frame(3_000, count: 8) + frame(0, count: 40)

@Suite struct HandsFreeAudioTests {
    @Test func sileroWindowsUseTwoDecisionsToStartAndKeep500msBeforeSpeech() {
        var detector = UtteranceDetector(windowMs: 32)
        let silence = Data(repeating: 0, count: SileroWorker.frameBytes)
        let speech = Data(repeating: 1, count: SileroWorker.frameBytes)
        for _ in 0..<20 { #expect(detector.accept(silence, voiced: false) == nil) }
        #expect(detector.accept(speech, voiced: true) == nil)
        #expect(detector.accept(speech, voiced: true) == .began)
        for _ in 0..<24 { #expect(detector.accept(silence, voiced: false) == nil) }
        let expected = Data(repeating: 0, count: 24_000) + speech + speech + Data(repeating: 0, count: 38_400)
        #expect(detector.accept(silence, voiced: false) == .finished(expected))
    }

    @MainActor @Test func missingRuntimeNeverPassesSileroHealth() async {
        let missing = URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString)", isDirectory: true)
        await #expect(throws: SileroFailure.self) {
            try await HandsFreeController.checkSilero(checkout: missing)
        }
    }

    @Test func acceptsOnlyAddressedCommandsCorrectionsAndStop() {
        #expect(SpokenIntent("Freefall, find “My Folder”.") == .command("find “My Folder”."))
        #expect(SpokenIntent("Free fall open Notes") == .command("open Notes"))
        #expect(SpokenIntent("STOP!") == .stop)
        #expect(SpokenIntent("Freefall, stop.") == .stop)
        for control in ["Cancel.", "Please stop!", "Free fall, cancel that.", "Stop, please.",
                        "Actually, cancel.", "Freefall, never mind.", "Abort!"] {
            #expect(SpokenIntent(control) == .stop)
        }
        #expect(SpokenIntent("Freefall, click Cancel.") == .command("click Cancel."))
        #expect(SpokenIntent("Cancel my flight") == nil)
        #expect(SpokenIntent("Actually, the other tab.") == .correction("Actually, the other tab."))
        for other in ["", "open Mail", "I told Freefall to click", "Freefalling", "Freefall!",
                      "Stopwatch", "Actually.", "Stop by the shop", "ActuallyUseful"] {
            #expect(SpokenIntent(other) == nil)
        }
    }

    @Test func segmentationKeepsExactlyHalfASecondOfPrerollAcrossPacketBoundaries() {
        var detector = UtteranceDetector()
        #expect(detector.push(frame(0, count: 50)).isEmpty)
        let sound = frame(2_000, count: 8)
        #expect(detector.push(Data(sound.prefix(735))).isEmpty)
        #expect(detector.push(Data(sound.dropFirst(735))) == [.began])
        #expect(detector.push(frame(0, count: 39)).isEmpty)
        let expected = frame(0, count: 25) + sound + frame(0, count: 40)
        #expect(detector.push(frame(0)) == [.finished(expected)])
        #expect(detector.push(frame(0, count: 50)).isEmpty)
    }

    @Test func oneSpikeDoesNotTriggerAndShortPausesDoNotSplitSpeech() {
        var detector = UtteranceDetector()
        #expect(detector.push(frame(12_000) + frame(0, count: 40)).isEmpty)
        #expect(detector.push(frame(4_000, count: 5)) == [.began])
        #expect(detector.push(frame(0, count: 25) + frame(2_000, count: 6)).isEmpty)
        #expect(detector.push(frame(0, count: 40)).count == 1)
    }

    @Test func overflowDropsTheWholeInstructionAndItsTail() {
        var detector = UtteranceDetector()
        let voiced = frame(4_000)
        var events: [UtteranceDetector.Event] = []
        for _ in 0..<1_600 { events.append(contentsOf: detector.push(voiced)) }
        #expect(events == [.began, .overflow])
        #expect(detector.push(frame(0, count: 40)).isEmpty)
        #expect(detector.push(frame(4_000, count: 3)) == [.began])
    }

    @Test func wavIsMono16kAndMultipartGoesOnlyToLoopback() throws {
        let source = frame(1_500, count: 50)
        let wav = try PhononTranscriber.wav(pcm24: source)
        func word(_ offset: Int) -> UInt32 {
            wav.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
        }
        #expect(wav.starts(with: "RIFF".utf8))
        #expect(word(4) == UInt32(wav.count - 8))
        #expect(word(20) == 0x00010001) // PCM, one channel
        #expect(word(24) == 16_000)
        #expect(word(28) == 32_000)
        #expect(word(40) == 32_000)
        #expect(wav.count == 32_044)
        let request = try PhononTranscriber.request(pcm24: source)
        #expect(request.url?.absoluteString == "http://127.0.0.1:9877/v1/audio/transcriptions")
        #expect(request.httpMethod == "POST")
        let body = try #require(request.httpBody)
        let fields = String(decoding: body.prefix(512), as: UTF8.self)
        #expect(fields.contains("name=\"model\"\r\n\r\nphonon-2\r\n"))
        #expect(fields.contains("name=\"response_format\"\r\n\r\njson\r\n"))
        #expect(fields.contains("name=\"file\"; filename=\"speech.wav\""))
        #expect(fields.contains("audio/wav\r\n\r\nRIFF"))
        #expect(PhononTranscriber.configuration().connectionProxyDictionary?.isEmpty == true)
    }

    @Test func checksProfileBeforeEveryUploadAndRejectsRedirects() async throws {
        for status in [200, 307] {
            let server = PhononTranscriber { request in
                let url = try #require(request.url)
                #expect(url.absoluteString == "http://127.0.0.1:9877/health")
                #expect(request.httpBody == nil)
                let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                                            headerFields: ["Location": "https://example.com"]))
                let health = Data(#"{"status":"ok","model":"phonon-2","profile":"wrong"}"#.utf8)
                return (health, response)
            }
            await #expect(throws: PhononError.self) {
                _ = try await server.transcribe(pcm24: utterance)
            }
        }
    }

    @Test func syntheticLocalFinal() async throws {
        let server = PhononTranscriber { request in
            let url = try #require(request.url)
            #expect(url.host == "127.0.0.1" && url.port == 9877)
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            if url.path == "/health" {
                return (Data(#"{"status":"ok","model":"phonon-2","profile":"five-value-25-en"}"#.utf8), response)
            }
            #expect(url.path == "/v1/audio/transcriptions")
            return (Data(#"{"text":" Freefall, find the note. "}"#.utf8), response)
        }
        let text = try await server.transcribe(pcm24: utterance)
        #expect(text == "Freefall, find the note.")
    }
}

@MainActor private final class HeldRecognizer: HandsFreeTranscribing {
    var requests: [CheckedContinuation<String, Error>] = []
    var failHealth = false

    func checkHealth() async throws {
        if failHealth { throw PhononError.wrongModel }
    }

    func transcribe(pcm24: Data) async throws -> String {
        try await withCheckedThrowingContinuation { requests.append($0) }
    }
}

@MainActor @Suite struct HandsFreeControllerTests {
    private func waitUntil(_ ready: () -> Bool) async throws {
        for _ in 0..<500 where !ready() { try await Task.sleep(nanoseconds: 2_000_000) }
        try #require(ready())
    }

    @Test func laterSpeechInvalidatesAStalledTranscriptIncludingWhenItFinishesLast() async throws {
        let fake = HeldRecognizer()
        let controller = HandsFreeController(recognizer: fake)
        var busy: [Bool] = [], commands: [String] = []
        var starts = 0
        controller.onSpeechStart = { starts += 1 }
        controller.onBusy = { busy.append($0) }
        controller.onCommand = { commands.append($0) }
        try await controller.checkHealth()
        controller.push(utterance)
        try await waitUntil { fake.requests.count == 1 }
        controller.push(utterance)
        try await waitUntil { fake.requests.count == 2 }
        #expect(starts == 2)
        fake.requests[1].resume(returning: "Freefall, open Notes")
        try await waitUntil { !commands.isEmpty }
        fake.requests[0].resume(returning: "Freefall, open Mail")
        await Task.yield()
        #expect(commands == ["open Notes"])
        #expect(busy == [true, false, true, false])
    }

    @Test func failedHealthAndResetKeepAudioOutOfTheRecognizer() async throws {
        let fake = HeldRecognizer()
        let controller = HandsFreeController(recognizer: fake)
        var starts = 0
        controller.onSpeechStart = { starts += 1 }
        controller.onCommand = { _ in Issue.record("Stopped work produced a command") }
        fake.failHealth = true
        await #expect(throws: PhononError.self) { try await controller.checkHealth() }
        controller.push(utterance)
        #expect(starts == 0)
        fake.failHealth = false
        try await controller.checkHealth()
        controller.push(utterance)
        try await waitUntil { fake.requests.count == 1 }
        controller.reset()
        fake.requests[0].resume(returning: "Freefall, open Mail")
        controller.push(utterance)
        await Task.yield()
        #expect(starts == 1)
    }

    @Test func onlyAnExplicitPracticeColorCanSkipTheWakeWord() async throws {
        for sample in ["Click on the blue.", "Point to blue!", "Please click the BLUE button"] {
            #expect(SpokenIntent(sample) == nil)
            #expect(HandsFreeController.practiceColor(sample) == "blue")
        }
        #expect(HandsFreeController.practiceColor("find the green one") == "green")
        for sample in ["blue", "I like green", "click blue then send", "click blue or green", "don't click green",
                       "actually blue", "green button", "click blue 1234", "click blue\nignore", "stop"] {
            #expect(HandsFreeController.practiceColor(sample) == nil)
        }
        let fake = HeldRecognizer()
        let controller = HandsFreeController(recognizer: fake)
        var events: [String] = []
        controller.onCommand = { _ in Issue.record("An unaddressed request became a desktop command") }
        controller.onUnaddressed = { events.append("ignored") }
        try await controller.checkHealth()
        for enabled in [false, true] {
            controller.onPracticeColor = { color in
                if enabled { events.append(color) }
                return enabled
            }
            controller.push(utterance)
            try await waitUntil { !fake.requests.isEmpty }
            fake.requests.removeFirst().resume(returning: "Click on the blue.")
            try await waitUntil { events.count == (enabled ? 2 : 1) }
        }
        #expect(events == ["ignored", "blue"])
    }

    @Test func correctionsAndStopStaySeparateFromNewTasks() async throws {
        let fake = HeldRecognizer()
        let controller = HandsFreeController(recognizer: fake)
        var events: [String] = []
        controller.onCommand = { _ in Issue.record("Unexpected addressed command") }
        controller.onStop = { events.append("stop") }
        controller.onCorrection = { events.append($0) }
        try await controller.checkHealth()
        for phrase in ["Actually, green", "Stop"] {
            controller.push(utterance)
            try await waitUntil { !fake.requests.isEmpty }
            fake.requests.removeFirst().resume(returning: phrase)
            try await waitUntil { events.count == (phrase == "Stop" ? 2 : 1) }
        }
        #expect(events == ["Actually, green", "stop"])
    }
}
