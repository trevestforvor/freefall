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
    var requests: [GuideRequest] = []
    var gates: [ActionGateRequest] = []
    var hints: [CGPoint?] = []
    var committed: [ScopedIntent] = []
    var typed = ""
    var onProgress: (() -> Void)?

    func start(duration: Duration = .seconds(15)) -> DesktopActions {
        let services = ActionServices(resolve: { [self] intent, _, _, frame, hint in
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
            return allow
        }, locate: { [self] request in
            requests.append(request)
            return GuideReply(x: 250, y: 300)
        })
        let actions = DesktopActions(services: services, capture: surface.source(), review: review,
                                     reviewDuration: duration)
        actions.begin(surface.target)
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
}
