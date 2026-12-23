import AppKit
import FreefallCore
import FreefallClient

/// Scoped actions are a separate session. Guide never upgrades an answer to
/// input. One UUID covers speech, planning, review and every individual write.
@MainActor final class DesktopActions: ObservableObject {
    enum Phase: Equatable { case off, switching, ready, hearing, planning, reviewing, acting }
    @Published private(set) var phase: Phase = .off
    @Published private(set) var status = "Choose an app for Actions."
    @Published private(set) var automatic = false
    @Published private(set) var completedSteps = 0
    @Published private(set) var totalSteps = 0
    var entered: Bool { phase != .off && phase != .switching }
    var busy: Bool { phase == .planning || phase == .acting }
    var onStop: ((String) -> Void)?
    private let services: ActionServices
    private let review: any ActionReviewing
    private let capture: HandsFreeGuideCapture
    private let desktopUI: Bool
    private let reviewDuration: Duration
    private let firstPause: Duration
    private let stepPause: Duration
    private var typingStarted = false
    private var tap: UserInputTap?
    private var overlay: OverlayController?
    private var renderer: HandsFreeGuide?
    private var target: GuideTarget?
    private var window: CGWindowID?
    private var geometry: CapturedFrame?
    private var generation = UUID()
    private var work: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var decision: CheckedContinuation<Bool, Never>?
    // Only the last verb is needed to interpret "Actually, …".
    private var previous: (verb: ScopedIntent, time: ContinuousClock.Instant)?
    private var inserted = 0

    convenience init(checkout: URL? = nil) {
        self.init(services: .local(checkout: checkout), capture: HandsFreeGuideCapture(),
                  review: ActionReview(), desktopUI: true)
    }

    /// Deterministic tests supply their own generated frames, reviewer and
    /// executor. The live fixture uses production timings and input monitoring.
    init(services: ActionServices, capture: HandsFreeGuideCapture, review: any ActionReviewing,
         reviewDuration: Duration = .seconds(15), desktopUI: Bool = false,
         firstPause: Duration = .milliseconds(900), stepPause: Duration = .milliseconds(500)) {
        self.services = services
        self.capture = capture
        self.review = review
        self.reviewDuration = reviewDuration
        self.desktopUI = desktopUI
        self.firstPause = firstPause
        self.stepPause = stepPause
    }

    func begin(_ selected: GuideTarget, automatic: Bool = false) {
        end()
        guard HandsFreeActionBackend.supports(selected),
              !automatic || HandsFreeActionBackend.supportsAutomaticTarget(selected) else {
            onStop?("Actions are unavailable in this app. Microphone off.")
            return
        }
        self.automatic = automatic
        target = selected
        phase = .switching
        status = "Bring \(selected.name) forward to start \(automatic ? "hands-free steps" : "reviewed actions")."
    }

    func checkFocus() -> Bool {
        guard let target else { return false }
        guard let id = capture.currentWindowID(target) else { return phase == .switching }
        if phase == .switching {
            window = id
            if desktopUI {
                guard startMonitor() else {
                    onStop?(ActionFailure.unavailable.localizedDescription)
                    return false
                }
                let panel = OverlayController()
                panel.model.onStop = { [weak self] in self?.onStop?("Actions stopped. Microphone off.") }
                renderer = HandsFreeGuide(bundleID: target.bundleID, overlay: panel)
                overlay = panel
                panel.show()
            }
            ready(automatic ? "Hands-free steps in \(target.name). Say “Freefall, search for blue sky.”" :
                  "Listening in \(target.name). Say “Freefall, click…” or “Freefall, type…”")
        }
        guard window == id, monitorOK else { return false }
        if let geometry, !capture.isCurrent(target, frame: geometry) {
            cancel("Window changed. Ask again.")
        }
        if let previous, ContinuousClock.now - previous.time > .seconds(30) { self.previous = nil }
        return true
    }

    private var monitorOK: Bool {
        !desktopUI || (tap?.isObserving == true && AXIsProcessTrusted() && CGPreflightScreenCaptureAccess())
    }

    private func startMonitor() -> Bool {
        let observer = UserInputTap(clock: SessionClock())
        observer.agentBusy = { [weak self] in
            guard let self else { return false }
            return self.busy || self.phase == .reviewing || self.phase == .hearing
        }
        observer.onEscape = { [weak self] in self?.onStop?("Escape pressed. Microphone off.") }
        observer.onInterruption = { [weak self] in self?.onStop?("Input monitor interrupted. Microphone off.") }
        observer.onDecision = { [weak self] decision, event in
            guard let self, self.entered else { return }
            if decision == .killAll { self.onStop?("Actions stopped. Microphone off."); return }
            if self.phase == .reviewing {
                // Movement to the card must remain possible. An unrelated
                // click, drag, key or scroll always withdraws the proposal.
                if event.kind == .mouseMove { return }
                if event.kind == .mouseDown || event.kind == .mouseDrag, let x = event.x, let y = event.y,
                   self.review.contains(CGPoint(x: x, y: y)) { return }
            }
            self.cancel("You took control. The action was stopped.")
        }
        guard observer.start() else { return false }
        tap = observer
        return true
    }

    private var micLabel: String { automatic ? "Auto steps · Mic on" : "Actions · Mic on" }

    private func ready(_ message: String, say: Bool = false) {
        phase = .ready
        status = message
        overlay?.model.set(state: .listening, text: micLabel)
        if say { overlay?.model.say(message) }
    }

    private func invalidate() {
        generation = UUID()
        work?.cancel()
        dismissReview(accepted: false)
        capture.cancel()
        geometry = nil
        renderer?.clear()
    }

    func end() {
        phase = .off
        invalidate()
        automatic = false
        completedSteps = 0
        totalSteps = 0
        typingStarted = false
        tap?.stop()
        tap = nil
        renderer?.close()
        renderer = nil
        overlay = nil
        target = nil
        window = nil
        previous = nil
        inserted = 0
        status = "Actions stopped. Microphone off."
    }

    func cancel(_ message: String = "Stopped. Microphone still on.") {
        guard entered else { return }
        invalidate()
        previous = nil
        let detail = inserted > 0 ? " Text already inserted stays in place." :
            (automatic && completedSteps > 0 ? " Completed steps stay in place." : "")
        ready(message + detail, say: true)
        typingStarted = false
        inserted = 0
    }

    /// Called on Silero onset, before Phonon or any model returns. Any speech,
    /// including an unaddressed interruption, invalidates the pending approval.
    func speechBegan() {
        guard entered else { return }
        invalidate()
        completedSteps = 0
        totalSteps = 0
        phase = .hearing
        status = "Listening for an action…"
        overlay?.model.set(state: .listening, text: automatic ? "Auto steps · Listening" : "Actions · Listening")
    }

    func unaddressed() {
        guard phase == .hearing else { return }
        if automatic { previous = nil }
        ready(inserted > 0 ? "Paused. Already inserted text stays in place." : "Listening. Say “Freefall” to ask.")
    }

    func transcribing(_ active: Bool) {
        guard phase == .hearing else { return }
        overlay?.model.set(state: active ? .working : .listening, text: active ? "Transcribing" : micLabel)
    }

    func receive(_ text: String, correction: Bool) {
        guard phase == .hearing, let target, let window,
              capture.currentWindowID(target) == window, monitorOK else { return }
        let prior = previous.flatMap { ContinuousClock.now - $0.time <= .seconds(30) ? $0.verb : nil }
        let steps: [ScopedIntent]
        if automatic {
            guard let parsed = ActionSequence.parse(text, correction: correction, previous: prior),
                  Self.supported(parsed) else {
                cancel("Use up to five named steps joined by “then”. Try “Freefall, search for blue sky.”")
                return
            }
            // A replacement is a new plan. Never append a correction to
            // possibly committed text or silently replay any old suffix.
            if correction && typingStarted && parsed.contains(where: \.isInsertion) {
                cancel("Check the existing text. Start a new request with “Freefall”.")
                return
            }
            steps = parsed
        } else {
            guard let intent = ActionVoice.parse(text, correction: correction, previous: prior) else {
                cancel("Try one action, such as “Freefall, click Search.”")
                return
            }
            steps = [intent]
        }
        if !correction { inserted = 0; typingStarted = false }
        completedSteps = 0
        totalSteps = steps.count
        remember(steps[0])
        phase = .planning
        status = "Checking the selected window and request…"
        overlay?.model.set(state: .working, text: automatic ? "Checking steps" : "Checking action")
        let old = work
        let token = generation
        let deadline = ContinuousClock.now + .seconds(30)
        work = Task { [weak self] in
            await old?.value
            guard let self, self.generation == token, !Task.isCancelled else { return }
            defer { if self.generation == token { self.work = nil } }
            await self.run(steps, target: target, window: window, token: token, deadline: deadline)
        }
    }

    private static func supported(_ steps: [ScopedIntent]) -> Bool {
        guard (1...ActionSequence.limit).contains(steps.count) else { return false }
        for (index, intent) in steps.enumerated() {
            guard HandsFreeActionBackend.supportsAutomatic(intent), intent.visualQuery == nil else { return false }
            if index > 0 && intent.isInsertion {
                guard case .click(let name) = steps[index - 1],
                      name.lowercased().hasSuffix(" field") else { return false }
            }
        }
        return true
    }

    private func remember(_ intent: ScopedIntent) {
        previous = (intent.isInsertion ? .type("") : .click(""), .now)
    }

    private func run(_ steps: [ScopedIntent], target: GuideTarget, window: CGWindowID, token: UUID,
                     deadline: ContinuousClock.Instant) async {
        do {
            if automatic {
                guard await services.preflight(steps) else { throw ActionFailure.denied }
            }
            var last: PreparedAction?
            for (index, intent) in steps.enumerated() {
                if index > 0 {
                    phase = .planning
                    remember(intent)
                    try await Task.sleep(for: HandsFreeActionBackend.settleTime)
                }
                try Task.checkCancellation()
                guard generation == token, monitorOK, capture.currentWindowID(target) == window,
                      !automatic || ContinuousClock.now < deadline else { throw ActionFailure.changed }
                if let geometry, !capture.isCurrent(target, frame: geometry) { throw ActionFailure.changed }
                let step = "\(index + 1) of \(steps.count)"
                if automatic {
                    status = "Checking step \(step)…"
                    overlay?.model.set(state: .working, text: "Checking \(step)")
                }
                let previousDisplay = geometry?.display
                // Each capture invalidates the preceding frame. Avoid checking
                // a retired sequence number from the focus watchdog.
                geometry = nil
                let frame = try await capture.capture(target)
                try Task.checkCancellation()
                guard generation == token, capture.currentWindowID(target) == window, monitorOK,
                      previousDisplay == nil || previousDisplay == frame.display else { throw ActionFailure.changed }
                var meta = frame
                meta.jpeg = Data()
                geometry = meta
                let action = try await services.prepare(intent, target: target, capture: capture, frame: frame,
                    automatic: automatic, after: last, requireEmpty: automatic && steps.count > 1 && intent.isInsertion)
                let valid: ResolvedAction.Valid = { [weak self] in
                    guard let self else { return false }
                    return self.generation == token && !Task.isCancelled && self.target == target &&
                        self.window == window && self.monitorOK && (!self.automatic || ContinuousClock.now < deadline) &&
                        self.capture.isCurrent(target, frame: meta)
                }
                guard valid(), let pixel = meta.mapping.toShot(action.point.x, action.point.y) else {
                    throw ActionFailure.changed
                }
                if let renderer {
                    guard renderer.present(x: pixel.x, y: pixel.y, answer: nil, mapping: meta.mapping) else {
                        throw ActionFailure.changed
                    }
                }
                if automatic {
                    phase = .acting
                    let summary: String
                    switch intent {
                    case .type(let literal): summary = "Type “\(literal)”"
                    case .click: summary = "Click \(action.label)"
                    }
                    status = "Step \(step) · \(summary)"
                    overlay?.model.set(state: .working, text: "\(step) · Say Stop")
                    overlay?.model.transcript(summary)
                    try await Task.sleep(for: index == 0 ? firstPause : stepPause)
                } else {
                    let preview = ActionPreview(id: token, app: target.name, label: action.label, intent: intent,
                        point: action.point, expires: .now + reviewDuration, alreadyInserted: inserted)
                    let accepted = await requestApproval(preview, token: token, target: target)
                    guard generation == token, !Task.isCancelled else { return }
                    guard accepted else { cancel("Action cancelled."); return }
                    guard valid(), ContinuousClock.now < preview.expires else { throw ActionFailure.expired }
                    phase = .acting
                    status = intent.isInsertion ? "Inserting text…" : "Clicking \(action.label)…"
                    overlay?.model.set(state: .working, text: intent.isInsertion ? "Typing · Say Stop" : "Clicking")
                }
                renderer?.clear()
                // Allow the preview to leave the window stack before the
                // executor runs the final unobstructed hit and focus checks.
                try await Task.sleep(for: .milliseconds(120))
                guard valid() else { throw ActionFailure.changed }
                if intent.isInsertion { typingStarted = true }
                let priorCount = automatic ? inserted : 0
                let count = try await action.commit(valid) { [weak self] count in
                    if self?.generation == token && intent.isInsertion { self?.inserted = priorCount + count }
                }
                try Task.checkCancellation()
                guard generation == token else { return }
                completedSteps = index + 1
                if automatic { last = action.nativePlan }
                if index == steps.count - 1 {
                    geometry = nil
                    if automatic {
                        previous = nil
                        inserted = 0
                        typingStarted = false
                        let summary = steps.count == 1 ? "Completed one step" : "Completed all \(steps.count) steps"
                        ready("\(summary) in \(target.name).", say: true)
                    } else {
                        ready(intent.isInsertion ? "Inserted \(count) characters." : "Clicked \(action.label).", say: true)
                    }
                }
            }
        } catch {
            guard generation == token, !Task.isCancelled else { return }
            let message = (error as? LocalizedError)?.errorDescription ?? "Action stopped. Please check the window."
            cancel(message)
        }
    }

    private func requestApproval(_ preview: ActionPreview, token: UUID, target: GuideTarget) async -> Bool {
        phase = .reviewing
        status = "Review the action in \(target.name). Say “Actually…” to change it."
        overlay?.model.set(state: .waiting, text: "Review action")
        return await withCheckedContinuation { continuation in
            decision = continuation
            expiry = Task { [weak self] in
                try? await Task.sleep(until: preview.expires, clock: .continuous)
                guard let self, !Task.isCancelled, self.generation == token, self.phase == .reviewing else { return }
                self.cancel("Approval expired. Ask again.")
            }
            review.show(preview) { [weak self] yes in
                guard let self, self.generation == token, self.phase == .reviewing,
                      self.decision != nil else { return }
                self.dismissReview(accepted: yes && ContinuousClock.now < preview.expires)
            }
        }
    }

    private func dismissReview(accepted: Bool) {
        expiry?.cancel()
        expiry = nil
        let callback = decision
        decision = nil
        review.dismiss()
        callback?.resume(returning: accepted)
    }
}

private extension ScopedIntent {
    var isInsertion: Bool {
        if case .type = self { return true }
        return false
    }
}
