import AppKit
import FreefallClient

/// One front window, one question, one cancellable Guide response. Keep the
/// current snapshot only for inference. Only geometry survives for validation.
@MainActor final class DesktopGuide: ObservableObject {
    typealias Inference = @MainActor (GuideRequest) async -> GuideReply
    private let capture: HandsFreeGuideCapture
    private let infer: Inference
    private let showsOverlay: Bool
    private var overlay: OverlayController?
    private var renderer: HandsFreeGuide?
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var prior: (text: String, at: ContinuousClock.Instant)?
    private var geometry: CapturedFrame?
    private(set) var target: GuideTarget?
    private(set) var entered = false
    @Published private(set) var busy = false
    @Published private(set) var status = "Choose the app you want help with."
    @Published private(set) var answer: String?
    var onStop: (() -> Void)?

    init(capture: HandsFreeGuideCapture? = nil, showsOverlay: Bool = true,
         infer: @escaping Inference = { request in await GuideWorker().run(request) }) {
        self.capture = capture ?? HandsFreeGuideCapture()
        self.showsOverlay = showsOverlay
        self.infer = infer
    }

    func begin(_ selected: GuideTarget) {
        end()
        target = selected
        status = "Bring \(selected.name) to the front, then say “Freefall” and ask a question."
    }

    /// Until the selected app comes forward, the session drops mic packets.
    /// Once it has, leaving the app ends listening instead of retargeting it.
    func checkFocus() -> Bool {
        guard let target else { return false }
        guard capture.isFrontmost(target) else { return !entered }
        if !entered {
            entered = true
            let panel = showsOverlay ? OverlayController() : nil
            panel?.model.onStop = { [weak self] in self?.onStop?() }
            renderer = HandsFreeGuide(bundleID: target.bundleID, overlay: panel)
            overlay = panel
            panel?.show()
            listening("Listening in \(target.name). Ask “Freefall, where is …?”")
        }
        if let geometry, !capture.isCurrent(target, frame: geometry) {
            invalidate()
            prior = nil
            listening("Window changed. Ask a new question.")
        }
        if let prior, ContinuousClock.now - prior.at > .seconds(30) { self.prior = nil }
        return true
    }

    private func listening(_ message: String) {
        status = message
        overlay?.model.set(state: .listening, text: "Guide · Mic on")
    }

    private func notice(_ message: String) {
        listening(message)
        overlay?.model.say(message)
    }

    func speechBegan() {
        // Hold only the previous window identity while recognizing a correction.
        invalidate(keepWindow: true)
        listening("Listening for a question…")
    }

    func transcribing() {
        overlay?.model.set(state: .working, text: "Transcribing")
    }

    func finishedTranscribing() { overlay?.model.set(state: .listening, text: "Guide · Mic on") }

    func stopQuestion() {
        invalidate()
        prior = nil
        notice("Stopped. Microphone still on.")
    }

    func end() {
        invalidate()
        prior = nil
        renderer?.close()
        renderer = nil
        overlay = nil
        entered = false
        target = nil
        status = "Guide stopped. Microphone off."
    }

    private func invalidate(keepWindow: Bool = false) {
        generation = UUID()
        task?.cancel()
        if !keepWindow || geometry == nil {
            capture.cancel()
            geometry = nil
        }
        answer = nil
        renderer?.clear()
        busy = false
    }

    func ask(_ question: String, correction: Bool) {
        guard let target, entered, capture.isFrontmost(target) else { return }
        if let geometry, !capture.isCurrent(target, frame: geometry) { prior = nil }
        invalidate()
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 500 else {
            notice("Please ask a shorter question.")
            return
        }
        let previous = correction ? prior : nil
        guard !correction || (previous.map { ContinuousClock.now - $0.at <= .seconds(30) } ?? false) else {
            notice("Start a new question with “Freefall”.")
            return
        }
        prior = (text, .now)
        let token = generation
        let old = task
        busy = true
        status = "Checking the selected window…"
        overlay?.model.set(state: .working, text: "Checking window")
        task = Task { [weak self] in
            // Wait for the old child to exit, even when several corrections
            // arrive in a row. A cancelled task can never publish a late reply.
            await old?.value
            guard let self, token == self.generation, !Task.isCancelled else { return }
            defer {
                if token == self.generation { self.busy = false; self.task = nil }
            }
            do {
                let frame = try await self.capture.capture(target)
                guard token == self.generation, !Task.isCancelled else { return }
                guard self.capture.isCurrent(target, frame: frame) else {
                    self.prior = nil
                    self.notice("Window changed. Ask again.")
                    return
                }
                var meta = frame
                meta.jpeg = Data()
                self.geometry = meta
                self.status = "Muse Glimmer is looking at the selected window…"
                self.overlay?.model.set(state: .working, text: "Checking with Glimmer")
                let reply = await self.infer(GuideRequest(text, previous: previous?.text, frame: frame))
                guard token == self.generation, !Task.isCancelled else { return }
                guard self.capture.isCurrent(target, frame: meta) else {
                    self.prior = nil
                    self.notice("Window changed. Ask again.")
                    return
                }
                guard reply.error == nil, self.renderer?.present(x: reply.x, y: reply.y, answer: reply.answer,
                                                                 mapping: meta.mapping) == true else {
                    self.prior = nil
                    self.notice(reply.problem)
                    return
                }
                self.answer = reply.answer
                self.listening(reply.x == nil ? "Guide answered." : "Guide is pointing in \(target.name).")
            } catch {
                guard token == self.generation, !Task.isCancelled else { return }
                self.prior = nil
                self.notice((error as? LocalizedError)?.errorDescription ?? "Guide couldn’t read this window safely.")
            }
        }
    }
}
