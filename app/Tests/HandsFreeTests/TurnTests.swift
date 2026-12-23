import Foundation
import FreefallCore
import Testing
@testable import FreefallHandsFree

@MainActor private final class ManualTurn: TurnWorker {
    var cancelled = false
    var target: Target?
    var reply: (@MainActor (Suggestion) -> Void)?

    func run(target: Target, swapped: Bool, completion: @escaping @MainActor (Suggestion) -> Void) throws {
        self.target = target
        reply = completion
    }

    func cancel() { cancelled = true }
}

@MainActor @Suite struct HandsFreeTurnTests {
    let green = Suggestion(color: .green, x: 750, y: 300, command_ms: 100)
    let blue = Suggestion(color: .blue, x: 250, y: 300, command_ms: 200)

    @Test func waitsForExitAndDropsLateReply() {
        var workers: [ManualTurn] = []
        let runner = TurnRunner {
            let worker = ManualTurn()
            workers.append(worker)
            return worker
        }
        runner.recognize("point to green", correction: false)
        runner.speechBegan()
        #expect(workers[0].cancelled)
        runner.recognize("Actually, the blue one.", correction: true)
        #expect(workers.count == 1)
        workers[0].reply?(green)
        #expect(runner.busy && runner.marker == nil)
        #expect(workers.count == 2 && workers[1].target == .blue)
        workers[1].reply?(blue)
        workers[0].reply?(green)
        #expect(runner.marker == blue && !runner.busy)
    }

    @Test func stopClearsReplacementAndAddressContext() {
        let worker = ManualTurn()
        let runner = TurnRunner { worker }
        runner.request(.green)
        runner.request(.blue)
        runner.stop()
        worker.reply?(green)
        runner.recognize("Actually, blue", correction: true)
        #expect(worker.target == .green && worker.cancelled)
        #expect(!runner.busy && runner.marker == nil)
    }

    @Test func claimsAreCheckedAgainstCurrentGeometry() {
        let worker = ManualTurn()
        let runner = TurnRunner { worker }
        runner.request(.blue)
        worker.reply?(green)
        #expect(runner.marker == nil)
        runner.flip()
        runner.request(.blue)
        worker.reply?(blue)
        #expect(runner.marker == nil)
        runner.request(.blue)
        worker.reply?(Suggestion(color: .blue, x: 750, y: 300))
        #expect(runner.marker?.x == 750)
        runner.speechBegan()
        #expect(runner.marker == nil)
    }

    @Test func lastCorrectionWinsDuringDrain() {
        let first = ManualTurn(), replacement = ManualTurn()
        var starts = 0
        let runner = TurnRunner {
            starts += 1
            return starts == 1 ? first : replacement
        }
        runner.request(.blue)
        for _ in 0..<100 {
            runner.request(.blue)
            runner.request(.green)
        }
        #expect(starts == 1)
        first.reply?(blue)
        #expect(starts == 2 && replacement.target == .green)
        replacement.reply?(green)
        #expect(runner.marker == green)
    }

    /// Reproduce races without real time, model requests or the microphone.
    /// Vary completion before speech, during decoding and after queueing. Then
    /// replay the stale callback before and after the replacement's reply.
    @Test func randomizedCancellationSchedules() {
        var seed: UInt64 = 8147
        func next(_ bound: UInt64) -> UInt64 {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return (seed >> 32) % bound
        }
        for _ in 0..<1_000 {
            let prior = ManualTurn(), current = ManualTurn()
            var starts = 0
            let runner = TurnRunner {
                starts += 1
                return starts == 1 ? prior : current
            }
            let original = next(2) == 0 ? green : blue
            let updated = original == green ? blue : green
            let arrival = next(3)
            let stop = next(4)
            runner.request(original == green ? .green : .blue)
            if arrival == 0 { prior.reply?(original) }
            runner.speechBegan()
            if arrival == 1 { prior.reply?(original) }
            if stop == 0 { runner.stop() }
            runner.recognize(updated == green ? "Actually green" : "Actually blue", correction: true)
            if stop == 1 { runner.stop() }
            if arrival == 2 { prior.reply?(original) }
            if stop == 2 { runner.stop() }
            prior.reply?(original)
            #expect(runner.marker == nil)
            current.reply?(updated)
            prior.reply?(original)
            #expect(!runner.busy)
            #expect(runner.marker == (stop == 3 ? updated : nil))
            #expect(starts <= 2)
        }
    }

    @Test func practiceShowsWhetherSpeechWasUnderstoodAndNeverRelaysShortcutsToDesktop() {
        let worker = ManualTurn()
        let session = VoiceSession(runner: TurnRunner { worker }, mic: NoCapture())
        #expect(session.microphoneStatus == "Mic off")
        session.controller.onSpeechStart?()
        #expect(session.speechDetected)
        let listening = session.runner.message
        session.controller.onBusy?(true)
        #expect(!session.speechDetected && session.transcribing)
        session.controller.onBusy?(false)
        session.controller.onUnaddressed?()
        #expect(!session.transcribing && session.runner.message != listening)
        #expect(session.runner.message.contains("Freefall") && worker.target == nil)
        for mode in [HandsFreeMode.actions, .guide, .goals] {
            session.mode = mode
            #expect(session.controller.onPracticeColor?("blue") == false)
            #expect(worker.target == nil)
            session.disarm("Window changed.")
            #expect(session.statusText == "Window changed.")
        }
        session.mode = .practice
        #expect(session.controller.onPracticeColor?("blue") == true)
        #expect(worker.target == .blue)
        session.disarm()
        worker.reply?(blue)
        #expect(session.runner.marker == nil && !session.speechDetected && !session.transcribing)
    }

    @Test func microphoneSelectionTracksReconnectedDevicesWithoutSilentFallback() {
        var inputs = MicrophoneInputs(devices: [
            AudioInputDevice(id: 4, uid: "built-in", name: "Internal microphone"),
            AudioInputDevice(id: 7, uid: "usb", name: "USB microphone")
        ], systemID: 4)
        #expect(inputs.systemLabel.contains("Internal microphone"))
        #expect(inputs.id(for: nil) == 4)
        #expect(inputs.id(for: "usb") == 7)
        inputs.devices[1].id = 19
        #expect(inputs.id(for: "usb") == 19)
        inputs.devices.removeLast()
        #expect(inputs.id(for: "usb") == nil)
    }

    @Test func meterIgnoresOldCallbacksAfterStopAndRestart() async throws {
        let microphone = NoCapture()
        let meter = InputMeter()
        meter.start(microphone)
        let stale = try #require(microphone.onLevel)
        stale(0.5)
        for _ in 0..<100 where meter.bars == 0 { try await Task.sleep(for: .milliseconds(1)) }
        #expect(meter.bars == InputMeter.count / 2 && meter.hasSignal)
        meter.start(microphone)
        stale(1)
        await Task.yield()
        #expect(meter.bars == 0 && !meter.hasSignal)
        microphone.onLevel?(2)
        for _ in 0..<100 where meter.bars == 0 { try await Task.sleep(for: .milliseconds(1)) }
        #expect(meter.bars == InputMeter.count)
        meter.stop()
        microphone.onLevel?(1)
        await Task.yield()
        #expect(meter.bars == 0 && !meter.hasSignal)
    }

    @Test func ambiguousAndNegativeInstructionsStayLocal() {
        for text in ["blueberry", "green or blue", "not blue", "don't click on green", "stop green", "yellow"] {
            #expect(Target(instruction: text) == nil)
        }
    }
}
