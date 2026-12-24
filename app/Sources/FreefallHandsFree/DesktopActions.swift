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
    @Published private(set) var goals = false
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
    private var typingStarted = false {
        didSet { if !typingStarted { typedPage = nil } }
    }
    private var typedPage: WebGoalPage?
    private var goalPending = false
    private var web: WebGoalSession?

    private enum Program {
        case fixed([ScopedIntent])
        case adaptive(GlimmerGoal)
    }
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

    func begin(_ selected: GuideTarget, automatic: Bool = false, goals: Bool = false) {
        end()
        guard !goals || automatic, HandsFreeActionBackend.supports(selected),
              !automatic || HandsFreeActionBackend.supportsAutomaticTarget(selected) else {
            onStop?("Actions are unavailable in this app. Microphone off.")
            return
        }
        self.automatic = automatic
        self.goals = goals
        web = goals && selected.usesWebGoals ? services.newWebSession() : nil
        target = selected
        phase = .switching
        let mode = goals ? "Glimmer Goals" : (automatic ? "hands-free steps" : "reviewed actions")
        status = "Bring \(selected.name) forward to start \(mode)."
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
            ready(goals ? "Glimmer Goals in \(target.name). Say “Freefall” followed by your goal." :
                  automatic ? "Hands-free steps in \(target.name). Say “Freefall, search for blue sky.”" :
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

    private var micLabel: String {
        goals ? "Goals · Mic on" : (automatic ? "Auto steps · Mic on" : "Actions · Mic on")
    }

    private func ready(_ message: String, say: Bool = false) {
        goalPending = false
        expiry?.cancel()
        expiry = nil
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
        goals = false
        web = nil
        goalPending = false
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
        status = goals ? "Listening for a goal…" : "Listening for an action…"
        overlay?.model.set(state: .listening, text: goals ? "Goals · Listening" : (automatic ? "Auto steps · Listening" : "Actions · Listening"))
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
        if goals {
            guard !correction || goalPending else {
                cancel("Say “Freefall” and describe a new goal.")
                return
            }
            guard !correction || !typingStarted || typedPage != nil else {
                cancel("Check the existing text. Start a new goal with “Freefall”.")
                return
            }
            guard let goal = GlimmerGoal(text, correction: correction) else {
                cancel("Try a short goal without sensitive details.")
                return
            }
            goalPending = true
            if !correction { typingStarted = false; inserted = 0 }
            completedSteps = 0
            totalSteps = 0
            schedule(.adaptive(goal), target: target, window: window)
            return
        }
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
        schedule(.fixed(steps), target: target, window: window)
    }

    private func schedule(_ program: Program, target: GuideTarget, window: CGWindowID) {
        phase = .planning
        status = "Checking the selected window and request…"
        overlay?.model.set(state: .working, text: automatic ? "Checking steps" : "Checking action")
        let old = work
        let token = generation
        let deadline = ContinuousClock.now + .seconds(goals ? 75 : 30)
        if goals {
            expiry = Task { [weak self] in
                try? await Task.sleep(until: deadline, clock: .continuous)
                guard let self, !Task.isCancelled, self.generation == token, self.goalPending else { return }
                self.cancel(GoalFailure.timeout.localizedDescription)
            }
        }
        work = Task { [weak self] in
            await old?.value
            guard let self, self.generation == token, !Task.isCancelled else { return }
            defer { if self.generation == token { self.work = nil } }
            await self.run(program, target: target, window: window, token: token, deadline: deadline)
        }
    }

    private static func supported(_ steps: [ScopedIntent]) -> Bool {
        guard (1...ActionSequence.limit).contains(steps.count) else { return false }
        for (index, intent) in steps.enumerated() {
            guard !intent.isWebNavigation, HandsFreeActionBackend.supportsAutomatic(intent),
                  intent.visualQuery == nil else { return false }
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

    private func run(_ program: Program, target: GuideTarget, window: CGWindowID, token: UUID,
                     deadline: ContinuousClock.Instant) async {
        do {
            switch program {
            case .fixed(let steps):
                if automatic {
                    guard await services.preflight(steps) else { throw ActionFailure.denied }
                }
                var last: PreparedAction?
                for (index, intent) in steps.enumerated() {
                    try Task.checkCancellation()
                    remember(intent)
                    let step = "\(index + 1) of \(steps.count)"
                    let frame = try await observe(target, window, token, deadline, step: step)
                    let action = try await services.prepare(intent, target: target, capture: capture, frame: frame,
                        automatic: automatic, after: last, requireEmpty: automatic && steps.count > 1 && intent.isInsertion)
                    let count = try await execute(action, intent, target, token, deadline, step: step)
                    completedSteps = index + 1
                    if automatic { last = action.nativePlan }
                    if !automatic {
                        geometry = nil
                        ready(intent.isInsertion ? "Inserted \(count) characters." : "Clicked \(action.label).", say: true)
                        return
                    }
                }
                let summary = steps.count == 1 ? "Completed one step" : "Completed all \(steps.count) steps"
                finish("\(summary) in \(target.name).")
            case .adaptive(var goal):
                var last: PreparedAction?
                var recentQuery: String?
                let web = self.web
                await web?.beginGoal()
                // The final observation can report completion only. It cannot
                // grant an extra action or extend the deadline.
                for index in 0...GlimmerGoal.limit {
                    try Task.checkCancellation()
                    let step = "\(index + 1)"
                    let page = try await web?.beforeCapture(target)
                    try Task.checkCancellation()
                    guard generation == token else { throw CancellationError() }
                    if index == 0, typingStarted {
                        // A correction during a committed search or link can
                        // resume only on a verified, different document.
                        guard let page, let typedPage, !typedPage.matches(page) else {
                            cancel("Check the existing text. Start a new goal with “Freefall”.")
                            return
                        }
                        typingStarted = false
                        inserted = 0
                    }
                    let frame = try await observe(target, window, token, deadline, step: step)
                    let controls: [GoalControl]
                    let shared: CapturedFrame
                    if let web, let page {
                        controls = try await services.discoverPage(target, capture, frame, page)
                        shared = try await web.share(frame, controls: controls, first: index == 0)
                    } else {
                        guard !target.usesWebGoals else { throw ActionFailure.denied }
                        controls = try await services.discover(target, capture, frame)
                        shared = frame
                    }
                    guard current(target, token, deadline) else { throw ActionFailure.changed }
                    let request = try goal.request(shared, controls: controls)
                    status = index == 0 ? "Glimmer is planning in \(target.name)…" :
                        "Glimmer is checking the result of step \(index)…"
                    overlay?.model.set(state: .working, text: index == 0 ? "Glimmer · Planning" : "Checking result")
                    let reply = await services.plan(request)
                    try await web?.check()
                    guard current(target, token, deadline) else { throw ActionFailure.changed }
                    guard let proposal = try goal.decide(reply, controls: controls) else {
                        totalSteps = completedSteps
                        finish(index == 0 ? "Glimmer found the goal already met. Check the window." :
                            "Glimmer reports the goal is complete. Check the result.")
                        return
                    }
                    let intent = proposal.intent
                    guard !intent.isWebNavigation || (goals && target.usesWebGoals && web != nil) else {
                        throw ActionFailure.denied
                    }
                    guard await services.preflight([intent]) else { throw ActionFailure.denied }
                    guard current(target, token, deadline) else { throw ActionFailure.changed }
                    let action = try await services.prepare(intent, target: target, capture: capture, frame: frame,
                        automatic: true, after: last, requireEmpty: intent.isInsertion, goalControl: proposal.control)
                    guard current(target, token, deadline) else { throw ActionFailure.changed }
                    let label = proposal.control.label
                    let followsPage = web != nil && (label.hasPrefix("link: ") ||
                        ["search button", "find button"].contains(label))
                    if intent.isInsertion { typedPage = page }
                    var changedPage = false
                    _ = try await execute(action, intent, target, token, deadline, step: step) {
                        if followsPage, let web {
                            changedPage = try await web.didPerform(proposal.control, query: recentQuery)
                        }
                    }
                    // A previous document's field and caret must never be
                    // treated as the selected field on the next page.
                    last = followsPage ? nil : action.nativePlan
                    if changedPage { typingStarted = false; inserted = 0 }
                    if case .type(let text) = intent { recentQuery = text }
                    else { recentQuery = nil }
                    goal.record(proposal)
                    completedSteps = goal.history.count
                    // A verified single-link request is finished. Do not share
                    // the destination with the model or invite a follow-up click.
                    if changedPage && goal.requestedOnlyThisLink(proposal.step) {
                        totalSteps = completedSteps
                        finish("Opened the requested link. Check the page.")
                        return
                    }
                }
                throw GoalFailure.limit
            }
        } catch {
            guard generation == token, !Task.isCancelled else { return }
            let message = (error as? LocalizedError)?.errorDescription ?? "Action stopped. Please check the window."
            if let failure = error as? WebGoalError, failure == .unsafe || failure == .changed {
                end()
                onStop?(message + " Microphone off.")
            } else {
                cancel(message)
            }
        }
    }

    private func finish(_ message: String) {
        geometry = nil
        previous = nil
        inserted = 0
        typingStarted = false
        ready(message, say: true)
    }

    private func observe(_ target: GuideTarget, _ window: CGWindowID, _ token: UUID,
                         _ deadline: ContinuousClock.Instant, step: String) async throws -> CapturedFrame {
        // A delayed page check must not overwrite a newer .hearing or .off.
        try Task.checkCancellation()
        guard generation == token else { throw ActionFailure.changed }
        phase = .planning
        if completedSteps > 0 { try await Task.sleep(for: HandsFreeActionBackend.settleTime) }
        try Task.checkCancellation()
        guard generation == token, monitorOK, capture.currentWindowID(target) == window,
              !automatic || ContinuousClock.now < deadline else { throw ActionFailure.changed }
        if let geometry, !capture.isCurrent(target, frame: geometry) { throw ActionFailure.changed }
        if automatic {
            status = goals ? "Checking the selected window…" : "Checking step \(step)…"
            overlay?.model.set(state: .working, text: goals ? "Goals · Checking" : "Checking \(step)")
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
        return frame
    }

    private func current(_ target: GuideTarget, _ token: UUID, _ deadline: ContinuousClock.Instant) -> Bool {
        guard generation == token, !Task.isCancelled, self.target == target, let geometry,
              let window, monitorOK, !automatic || ContinuousClock.now < deadline else { return false }
        return capture.currentWindowID(target) == window && capture.isCurrent(target, frame: geometry)
    }

    private func execute(_ action: ResolvedAction, _ intent: ScopedIntent, _ target: GuideTarget,
                         _ token: UUID, _ deadline: ContinuousClock.Instant, step: String,
                         afterCommit: () async throws -> Void = {}) async throws -> Int {
        guard let meta = geometry else { throw ActionFailure.changed }
        let index = completedSteps
        let valid: ResolvedAction.Valid = { [weak self] in
            guard let self, self.geometry?.seq == meta.seq else { return false }
            return self.current(target, token, deadline)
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
            case .scroll(let direction): summary = direction.label.capitalized
            }
            status = "Step \(step) · \(summary)"
            overlay?.model.set(state: .working, text: "\(step) · Say Stop")
            overlay?.model.transcript(summary)
            try await Task.sleep(for: index == 0 ? firstPause : stepPause)
        } else {
            let preview = ActionPreview(id: token, app: target.name, label: action.label, intent: intent,
                point: action.point, expires: .now + reviewDuration, alreadyInserted: inserted)
            let accepted = await requestApproval(preview, token: token, target: target)
            guard generation == token, !Task.isCancelled else { throw CancellationError() }
            guard accepted else { cancel("Action cancelled."); throw CancellationError() }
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
        // If speech began while AXPress was running, keep the exact
        // committed transition for the next request. Never advance this
        // request's history or UI after cancellation.
        try await afterCommit()
        try Task.checkCancellation()
        guard generation == token else { throw CancellationError() }
        return count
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
