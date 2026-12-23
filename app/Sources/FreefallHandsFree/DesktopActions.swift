import AppKit
import FreefallCore
import FreefallClient

/// Scoped actions are a separate session. Guide never upgrades an answer to
/// input. One UUID covers speech, planning, review and every individual write.
@MainActor final class DesktopActions: ObservableObject {
    enum Phase: Equatable { case off, switching, ready, hearing, planning, reviewing, acting }
    @Published private(set) var phase: Phase = .off
    @Published private(set) var status = "Choose an app for Actions."
    var entered: Bool { phase != .off && phase != .switching }
    var busy: Bool { phase == .planning || phase == .acting }
    var onStop: ((String) -> Void)?
    private let services: ActionServices
    private let review: any ActionReviewing
    private let capture: HandsFreeGuideCapture
    private let desktopUI: Bool
    private let reviewDuration: Duration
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

    init(checkout: URL? = nil) {
        services = .local(checkout: checkout)
        capture = HandsFreeGuideCapture()
        review = ActionReview()
        desktopUI = true
        reviewDuration = .seconds(15)
    }

    /// Deterministic tests supply their own generated frames, reviewer and
    /// executor. There is no user setting to bypass the physical review.
    init(services: ActionServices, capture: HandsFreeGuideCapture, review: any ActionReviewing,
         reviewDuration: Duration = .seconds(15), desktopUI: Bool = false) {
        self.services = services
        self.capture = capture
        self.review = review
        self.reviewDuration = reviewDuration
        self.desktopUI = desktopUI
    }

    func begin(_ selected: GuideTarget) {
        end()
        guard HandsFreeActionBackend.supports(selected) else {
            onStop?("Actions are unavailable in this app. Microphone off.")
            return
        }
        target = selected
        phase = .switching
        status = "Bring \(selected.name) forward. Say “Freefall, click Search.”"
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
            ready("Listening in \(target.name). Say “Freefall, click…” or “Freefall, type…”")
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

    private func ready(_ message: String, say: Bool = false) {
        phase = .ready
        status = message
        overlay?.model.set(state: .listening, text: "Actions · Mic on")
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
        ready(inserted > 0 ? "Stopped. Already inserted text stays in place." : message, say: true)
        inserted = 0
    }

    /// Called on Silero onset, before Phonon or any model returns. Any speech,
    /// including an unaddressed interruption, invalidates the pending approval.
    func speechBegan() {
        guard entered else { return }
        invalidate()
        phase = .hearing
        status = "Listening for an action…"
        overlay?.model.set(state: .listening, text: "Actions · Listening")
    }

    func unaddressed() {
        guard phase == .hearing else { return }
        ready(inserted > 0 ? "Paused. Already inserted text stays in place." : "Listening. Say “Freefall” to ask.")
    }

    func transcribing(_ active: Bool) {
        guard phase == .hearing else { return }
        overlay?.model.set(state: active ? .working : .listening, text: active ? "Transcribing" : "Actions · Mic on")
    }

    func receive(_ text: String, correction: Bool) {
        guard phase == .hearing, let target, let window,
              capture.currentWindowID(target) == window, monitorOK else { return }
        let prior = previous.flatMap { ContinuousClock.now - $0.time <= .seconds(30) ? $0.verb : nil }
        guard let intent = ActionVoice.parse(text, correction: correction, previous: prior) else {
            cancel("Try one action, such as “Freefall, click Search.”")
            return
        }
        if !correction { inserted = 0 }
        switch intent {
        case .type: previous = (.type(""), .now)
        case .click: previous = (.click(""), .now)
        }
        phase = .planning
        status = "Checking the selected window and control…"
        overlay?.model.set(state: .working, text: "Checking action")
        let old = work
        let token = generation
        work = Task { [weak self] in
            await old?.value
            guard let self, self.generation == token, !Task.isCancelled else { return }
            defer { if self.generation == token { self.work = nil } }
            await self.plan(intent, target: target, window: window, token: token)
        }
    }

    private func plan(_ intent: ScopedIntent, target: GuideTarget, window: CGWindowID, token: UUID) async {
        do {
            guard capture.currentWindowID(target) == window else { throw ActionFailure.changed }
            let frame = try await capture.capture(target)
            try Task.checkCancellation()
            guard generation == token, capture.currentWindowID(target) == window, monitorOK else { throw ActionFailure.changed }
            var meta = frame
            meta.jpeg = Data()
            geometry = meta
            let action = try await services.prepare(intent, target: target, capture: capture, frame: frame)
            let valid: ResolvedAction.Valid = { [weak self] in
                guard let self else { return false }
                return self.generation == token && !Task.isCancelled && self.target == target &&
                    self.window == window && self.monitorOK && self.capture.isCurrent(target, frame: meta)
            }
            guard valid(), let pixel = meta.mapping.toShot(action.point.x, action.point.y) else { throw ActionFailure.changed }
            let preview = ActionPreview(id: token, app: target.name, label: action.label, intent: intent,
                                        point: action.point, expires: .now + reviewDuration, alreadyInserted: inserted)
            phase = .reviewing
            status = "Review the action in \(target.name). Say “Actually…” to change it."
            overlay?.model.set(state: .waiting, text: "Review action")
            renderer?.present(x: pixel.x, y: pixel.y, answer: nil, mapping: meta.mapping)
            let accepted = await withCheckedContinuation { continuation in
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
            guard generation == token, !Task.isCancelled else { return }
            guard accepted else { cancel("Action cancelled."); return }
            guard valid(), ContinuousClock.now < preview.expires else { throw ActionFailure.expired }
            phase = .acting
            inserted = 0
            renderer?.clear()
            status = preview.isTyping ? "Inserting text…" : "Clicking \(action.label)…"
            overlay?.model.set(state: .working, text: preview.isTyping ? "Typing · Say Stop" : "Clicking")
            // Let the nonactivating panel leave the window stack before the
            // executor performs its own unobstructed hit test.
            try await Task.sleep(for: .milliseconds(120))
            guard valid() else { throw ActionFailure.changed }
            let count = try await action.commit(valid) { [weak self] count in
                if self?.generation == token && preview.isTyping { self?.inserted = count }
            }
            guard generation == token, !Task.isCancelled else { return }
            geometry = nil
            ready(preview.isTyping ? "Inserted \(count) characters." : "Clicked \(action.label).", say: true)
        } catch {
            guard generation == token, !Task.isCancelled else { return }
            let message = (error as? LocalizedError)?.errorDescription ?? "Action stopped. Please check the window."
            cancel(message)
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
