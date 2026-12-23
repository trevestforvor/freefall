import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallHandsFree

/// Keep even dismissed callbacks so tests can deliver late and repeated decisions.
@MainActor final class ReviewProbe: ActionReviewing {
    private let panel: ActionReview?
    init(panel: ActionReview? = nil) { self.panel = panel }
    var previews: [ActionPreview] = []
    var replies: [@MainActor (Bool) -> Void] = []
    private(set) var visible = false

    func show(_ preview: ActionPreview, reply: @escaping @MainActor (Bool) -> Void) {
        previews.append(preview)
        replies.append(reply)
        visible = true
        panel?.show(preview, reply: reply)
    }

    func contains(_ point: CGPoint) -> Bool { panel?.contains(point) ?? false }
    func dismiss() { visible = false; panel?.dismiss() }
}

@MainActor private final class ActionProbe {
    let surface = GuideTestSurface()
    let review = ReviewProbe()
    var allow = true
    var preflightOK = true
    var delayFirst = false
    var releaseFirst: CheckedContinuation<Bool, Never>?
    var plans: [[ScopedIntent]] = []
    var emptyChecks: [Bool] = []
    var whenChecked: ((Int) -> Void)?
    var requests: [GuideRequest] = []
    var gates: [ActionGateRequest] = []
    var hints: [CGPoint?] = []
    var committed: [ScopedIntent] = []
    var typed = ""
    var onProgress: (() -> Void)?

    func start(duration: Duration = .seconds(15), automatic: Bool = false) -> DesktopActions {
        let services = ActionServices(resolve: { [self] intent, _, _, frame, context in
            #expect(context.automatic == automatic)
            emptyChecks.append(context.requireEmpty)
            let hint = context.hint
            #expect(frame.jpeg.isEmpty)
            hints.append(hint)
            let point = hint ?? CGPoint(x: -400, y: 200)
            return ResolvedAction(point: point, label: "Search") { [self] valid, progress in
                committed.append(intent)
                guard valid() else { throw CancellationError() }
                guard case .type(let text) = intent else { return 1 }
                typed += String(text.prefix(6))
                progress(typed.count)
                onProgress?()
                guard valid() else { throw CancellationError() }
                typed += String(text.dropFirst(6))
                return text.count
            }
        }, allows: { [self] gate in
            gates.append(gate)
            whenChecked?(gates.count)
            return allow
        }, locate: { [self] request in
            requests.append(request)
            return GuideReply(x: 250, y: 300)
        }, preflight: { [self] steps in
            plans.append(steps)
            if delayFirst && plans.count == 1 {
                return await withCheckedContinuation { releaseFirst = $0 }
            }
            return preflightOK
        })
        let actions = DesktopActions(services: services, capture: surface.source(), review: review,
                                     reviewDuration: duration, firstPause: .zero, stepPause: .zero)
        actions.begin(surface.target, automatic: automatic)
        #expect(actions.checkFocus())
        return actions
    }
}

@MainActor @Suite struct DesktopActionsTests {
    private func wait(_ done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        try #require(done())
    }

    private func say(_ text: String, to actions: DesktopActions, correction: Bool = false) {
        actions.speechBegan()
        actions.receive(text, correction: correction)
    }

    @Test func correctionNeedsFreshApprovalAndCanCommitOnlyOnce() async throws {
        let probe = ActionProbe(), review = probe.review
        let actions = probe.start()
        defer { actions.end() }
        say("Click Search", to: actions)
        try await wait { review.previews.count == 1 }
        say("Actually, Help", to: actions, correction: true)
        try await wait { review.previews.count == 2 }
        #expect(review.previews[0].id != review.previews[1].id)
        review.replies[0](true)
        #expect(actions.phase == .reviewing && review.visible && probe.committed.isEmpty)
        review.replies[1](true)
        review.replies[1](true)
        try await wait { actions.phase == .ready }
        #expect(probe.committed == [.click("Help")])
        #expect(probe.requests.isEmpty && probe.surface.captures == 2)
    }

    @Test func expiryStopAndEndWithdrawApproval() async throws {
        for reason in ["expiry", "stop", "end"] {
            let probe = ActionProbe()
            let actions = probe.start(duration: reason == "expiry" ? .zero : .seconds(15))
            defer { actions.end() }
            say("Click Search", to: actions)
            try await wait { !probe.review.previews.isEmpty }
            switch reason {
            case "expiry": try await wait { actions.phase == .ready }
            case "stop": actions.cancel()
            default: actions.end()
            }
            probe.review.replies[0](true)
            #expect(!probe.review.visible && probe.committed.isEmpty)
            #expect(actions.phase == (reason == "end" ? .off : .ready))
        }
    }

    @Test func speechStopsTypingAtTheLastConfirmedChunk() async throws {
        let probe = ActionProbe()
        let actions = probe.start()
        defer { actions.end() }
        probe.onProgress = { [weak actions] in actions?.speechBegan() }
        say("Type orange juice", to: actions)
        try await wait { probe.review.visible }
        probe.review.replies[0](true)
        try await wait { actions.phase == .hearing }
        #expect(probe.typed == "orange")
        actions.receive("Actually, violet", correction: true)
        try await wait { probe.review.previews.count == 2 }
        #expect(probe.review.previews[1].alreadyInserted == 6)
        #expect(probe.review.previews[1].intent == .type("violet"))
        probe.review.replies[0](true)
        #expect(probe.typed == "orange" && probe.requests.isEmpty && probe.review.visible)
    }

    @Test func losingFocusOrChangingWindowsInvalidatesApproval() async throws {
        for lostFocus in [false, true] {
            let probe = ActionProbe()
            let actions = probe.start()
            defer { actions.end() }
            say("Click Search", to: actions)
            try await wait { probe.review.visible }
            let original = try #require(probe.surface.window)
            probe.surface.window = lostFocus ? nil : GuideWindow(number: 2, bounds: original.bounds, display: original.display)
            #expect(!actions.checkFocus())
            probe.review.replies[0](true)
            try await wait { actions.phase == .ready }
            #expect(probe.committed.isEmpty)
        }
    }

    @Test func onlyVisualRequestsUseTheModelAndEveryProposalNeedsTheGate() async throws {
        let probe = ActionProbe()
        probe.allow = false
        let actions = probe.start()
        defer { actions.end() }
        for text in ["Type private draft", "Click Search", "Click blue button"] {
            say(text, to: actions)
            try await wait { actions.phase == .ready }
        }
        #expect(probe.review.previews.isEmpty && probe.committed.isEmpty)
        #expect(probe.gates.map(\.kind) == ["type", "click", "click"])
        try #require(probe.requests.count == 1 && probe.hints.count == 3)
        let request = probe.requests[0]
        #expect(request.task == "Point to the blue button." && request.previous == nil && !request.jpeg.isEmpty)
        let p = try probe.surface.frame().mapping.toGlobal(250, 300)
        #expect(probe.hints == [nil, nil, CGPoint(x: p.x, y: p.y)])
    }

    @Test func excludedAppCannotCaptureOrRequestAHint() async throws {
        let probe = ActionProbe()
        let actions = probe.start()
        let target = GuideTarget(identity: probe.surface.target.identity, name: "Terminal", bundleID: "com.apple.Terminal")
        actions.begin(target)
        say("Click blue button", to: actions)
        #expect(!actions.checkFocus() && actions.phase == .off)
        #expect(probe.surface.captures == 0 && probe.requests.isEmpty && probe.review.previews.isEmpty)
    }

    @Test func ambientSpeechWithdrawsReviewWithoutStartingAnotherAction() async throws {
        let probe = ActionProbe()
        let actions = probe.start()
        defer { actions.end() }
        say("Click Search", to: actions)
        try await wait { probe.review.visible }
        actions.speechBegan()
        #expect(!probe.review.visible)
        actions.unaddressed()
        probe.review.replies[0](true)
        #expect(actions.phase == .ready && probe.committed.isEmpty && probe.review.previews.count == 1)
    }

    @Test func automaticIsExplicitAndResetsWithTheSessionAndApp() {
        let probe = ActionProbe()
        let actions = probe.start()
        let session = VoiceSession(runner: TurnRunner(), mic: NoCapture(), actions: actions)
        session.mode = .actions
        session.selected = probe.surface.target
        #expect(session.canAutomate && !session.automaticSteps && !actions.automatic)
        session.automaticSteps = true
        session.selected = nil
        #expect(!session.automaticSteps && !session.canAutomate)
        session.selected = probe.surface.target
        session.automaticSteps = true
        actions.begin(probe.surface.target, automatic: true)
        #expect(actions.automatic)
        session.disarm()
        #expect(!session.automaticSteps && !actions.automatic && actions.phase == .off)
    }

    @Test func onePreflightAndAFreshLocalResolutionForEveryStep() async throws {
        let probe = ActionProbe()
        let actions = probe.start(automatic: true)
        defer { actions.end() }
        say("Search for blue sky, then click Next", to: actions)
        try await wait { actions.phase == .ready }
        let expected: [ScopedIntent] = [.click("search field"), .type("blue sky"), .click("search button"), .click("Next")]
        #expect(probe.plans == [expected] && probe.committed == expected)
        #expect(probe.gates.count == 4 && probe.surface.captures == 4 && actions.completedSteps == 4)
        #expect(probe.emptyChecks == [false, true, false, false])
        #expect(probe.review.previews.isEmpty && probe.requests.isEmpty)
        say("Actually, search for green hills", to: actions, correction: true)
        #expect(actions.phase == .ready && probe.plans.count == 1)
    }

    @Test func rejectsBadSuffixOrDeniedPreflightBeforeCapture() async throws {
        let probe = ActionProbe()
        let actions = probe.start(automatic: true)
        defer { actions.end() }
        for text in ["click Search then click Send", "click Search then click blue button",
                     "click Next then type blue sky", "click Next then click More", "type a password",
                     "click Next then click Next then click Next then click Next then click Next then click Next"] {
            say(text, to: actions)
            #expect(actions.phase == .ready)
        }
        #expect(probe.plans.isEmpty)
        probe.preflightOK = false
        say("click Search field then type blue sky", to: actions)
        try await wait { actions.phase == .ready }
        #expect(probe.plans.count == 1 && probe.requests.isEmpty && probe.gates.isEmpty)
        #expect(probe.surface.captures == 0 && probe.committed.isEmpty && probe.review.previews.isEmpty)
    }

    @Test func deniedStepAndWindowChangeDiscardRemainder() async throws {
        for changeWindow in [false, true] {
            let probe = ActionProbe()
            let actions = probe.start(automatic: true)
            defer { actions.end() }
            probe.whenChecked = { [weak probe] step in
                if step == 2 {
                    if changeWindow { probe?.surface.window = nil } else { probe?.allow = false }
                }
            }
            say("search for blue sky", to: actions)
            try await wait { actions.phase == .ready }
            #expect(probe.committed == [.click("search field")] && probe.typed.isEmpty)
            #expect(probe.gates.count == 2 && probe.review.previews.isEmpty)
        }
    }

    @Test func interruptionBeforeTypingDropsTheSuffixAndCanStartANewPlan() async throws {
        let probe = ActionProbe()
        let actions = probe.start(automatic: true)
        defer { actions.end() }
        say("search for blue sky", to: actions)
        try await wait { actions.completedSteps == 1 && actions.phase == .acting }
        say("Actually, type green hills then click Search", to: actions, correction: true)
        try await wait { actions.phase == .ready }
        #expect(probe.committed == [.click("search field"), .type("green hills"), .click("Search")])
        #expect(probe.typed == "green hills" && probe.plans.count == 2)
        #expect(probe.gates.count == 4 && probe.review.previews.isEmpty)
    }

    @Test func stopOrUnaddressedSpeechDuringPreviewNeverCommits() async throws {
        for interruption in ["stop", "ambient", "takeover", "end"] {
            let probe = ActionProbe()
            let actions = probe.start(automatic: true)
            defer { actions.end() }
            say("click Search then click Next", to: actions)
            try await wait { actions.phase == .acting }
            switch interruption {
            case "stop": actions.speechBegan(); actions.cancel()
            case "ambient": actions.speechBegan(); actions.unaddressed()
            case "takeover": actions.cancel("You took control.")
            default: actions.end()
            }
            try await Task.sleep(for: .milliseconds(180))
            #expect(probe.committed.isEmpty && probe.gates.count == 1 && probe.review.previews.isEmpty)
        }
    }

    @Test func partialAutomaticInsertionCannotAppendACorrectionOrContinue() async throws {
        let probe = ActionProbe()
        let actions = probe.start(automatic: true)
        defer { actions.end() }
        probe.onProgress = { [weak actions] in actions?.speechBegan() }
        say("search for orange juice", to: actions)
        try await wait { actions.phase == .hearing }
        #expect(probe.typed == "orange")
        actions.receive("Actually, type green hills", correction: true)
        try await Task.sleep(for: .milliseconds(170))
        #expect(probe.typed == "orange" && probe.committed.count == 2 && probe.plans.count == 1)
        #expect(actions.phase == .ready)
    }


    @Test func latePreflightCannotResurrectAnInterruptedRequest() async throws {
        let probe = ActionProbe()
        probe.delayFirst = true
        let actions = probe.start(automatic: true)
        defer { actions.end() }
        say("search for blue sky", to: actions)
        try await wait { probe.releaseFirst != nil }
        say("Actually, click Next", to: actions, correction: true)
        probe.releaseFirst?.resume(returning: true)
        probe.releaseFirst = nil
        try await wait { actions.phase == .ready }
        #expect(probe.plans.count == 2 && probe.surface.captures == 1)
        #expect(probe.committed == [.click("Next")] && probe.gates.count == 1)
    }

    @Test func reviewedSessionNeverAcceptsAnAutomaticChain() {
        let probe = ActionProbe()
        let actions = probe.start()
        defer { actions.end() }
        say("click Search field then type blue sky then click Search", to: actions)
        #expect(actions.phase == .ready && !actions.automatic)
        #expect(probe.plans.isEmpty && probe.review.previews.isEmpty && probe.surface.captures == 0)
    }
}
