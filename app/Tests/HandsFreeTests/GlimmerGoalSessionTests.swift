import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallHandsFree

/// A private generated window. The planner may deliberately ignore cancellation.
@MainActor private final class GoalHarness {
    let surface = GuideTestSurface()
    let review = ReviewProbe()
    var requests: [GoalRequest] = []
    var frames: [UInt32] = []
    var operations: [ScopedIntent] = []
    var checked: [ScopedIntent] = []
    var labels: [String] = []
    var hold = false
    var delayed: CheckedContinuation<GoalReply, Never>?
    var allow = true
    var interruptTyping: (() -> Void)?
    var single: GoalReply?

    func start() -> DesktopActions {
        let services = ActionServices(resolve: { [self] intent, target, _, frame, context in
            let choice = try #require(context.goalControl)
            #expect(target == surface.target && context.automatic && context.hint == nil)
            #expect(frame.jpeg.isEmpty && frame.seq == frames.last)
            if case .type = intent { #expect(context.requireEmpty) }
            let p = frame.mapping.toGlobal(Double(choice.x), Double(choice.y))
            return ResolvedAction(point: CGPoint(x: p.x, y: p.y), label: choice.label) { [self] valid, progress in
                try #require(valid())
                operations.append(intent)
                if case .type(let literal) = intent {
                    progress(6)
                    interruptTyping?()
                    guard valid() else { throw CancellationError() }
                    return literal.count
                }
                return 1
            }
        }, allows: { [self] gate in
            labels.append(gate.label)
            return allow
        }, locate: { _ in
            Issue.record("A goal reached the legacy visual lookup.")
            return GuideReply(error: "invalid")
        }, preflight: { [self] steps in
            checked.append(contentsOf: steps)
            return steps.count == 1
        }, discover: { [self] _, _, frame in
            frames.append(frame.seq)
            // Reorder controls after typing. No id is stable between frames.
            let typed = operations.count >= 2
            let field = GoalControl(id: typed ? 2 : 1, label: "search field", x: 205, y: 312,
                                    focused: !operations.isEmpty, empty: !typed)
            let button = GoalControl(id: typed ? 1 : 2, label: "search button", x: 724, y: 312,
                                     focused: false, empty: false)
            return typed ? [button, field] : [field, button]
        }, plan: { [self] request in
            requests.append(request)
            if hold {
                hold = false
                return await withCheckedContinuation { delayed = $0 }
            }
            if let single { return single }
            switch request.history.count {
            case 0: return GoalReply(action: "click", id: 1)
            case 1: return GoalReply(action: "type", id: 1,
                                     text: request.task.contains("green") ? "green hills" : "blue sky")
            case 2: return GoalReply(action: "click", id: 1)
            default: return GoalReply(action: "done")
            }
        })
        let actions = DesktopActions(services: services, capture: surface.source(), review: review,
                                     firstPause: .zero, stepPause: .zero)
        actions.begin(surface.target, automatic: true, goals: true)
        #expect(actions.checkFocus() && actions.goals && actions.automatic)
        return actions
    }
}

@MainActor @Suite struct GlimmerGoalSessionTests {
    private func wait(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        try #require(predicate())
    }

    private func ask(_ actions: DesktopActions) {
        actions.speechBegan()
        actions.receive("Show me results for blue sky.", correction: false)
    }

    @Test func aFreshObservationAfterEveryStepIncludingCompletion() async throws {
        let harness = GoalHarness(), actions = harness.start()
        defer { actions.end() }
        ask(actions)
        try await wait { actions.phase == .ready }
        #expect(actions.completedSteps == 3 && harness.surface.captures == 4)
        #expect(harness.requests.map { $0.history.count } == [0, 1, 2, 3])
        #expect(harness.requests.allSatisfy { !$0.jpeg.isEmpty && $0.task == "Show me results for blue sky." })
        #expect(Set(harness.frames).count == 4)
        #expect(harness.operations == [.click("search field"), .type("blue sky"), .click("search button")])
        #expect(harness.checked == harness.operations && harness.labels == ["search field", "search field", "search button"])
        #expect(harness.review.previews.isEmpty)
        actions.speechBegan()
        actions.receive("Actually, find green hills", correction: true)
        #expect(actions.phase == .ready && harness.requests.count == 4)
    }

    @Test func correctionInvalidatesALateModelResponseAndStartsClean() async throws {
        let harness = GoalHarness(), actions = harness.start()
        defer { actions.end() }
        harness.hold = true
        ask(actions)
        try await wait { harness.delayed != nil }
        actions.speechBegan()
        actions.receive("Actually, find green hills", correction: true)
        harness.delayed?.resume(returning: GoalReply(action: "click", id: 1))
        try await wait { actions.phase == .ready }
        #expect(harness.requests.count == 5)
        #expect(harness.requests.dropFirst().allSatisfy { $0.task == "find green hills" })
        #expect(harness.requests.dropFirst().first?.history.isEmpty == true)
        #expect(harness.operations == [.click("search field"), .type("green hills"), .click("search button")])
        #expect(harness.checked == harness.operations)
    }

    @Test func approvalCannotSurviveStopTakeoverOrStaleWindow() async throws {
        for reason in ["stop", "ambient", "end", "takeover", "window"] {
            let harness = GoalHarness(), actions = harness.start()
            defer { actions.end() }
            harness.hold = true
            ask(actions)
            try await wait { harness.delayed != nil }
            switch reason {
            case "stop": actions.speechBegan(); actions.cancel()
            case "ambient": actions.speechBegan(); actions.unaddressed()
            case "end": actions.end()
            case "takeover": actions.cancel("You took control.")
            default: harness.surface.window = nil
            }
            harness.delayed?.resume(returning: GoalReply(action: "click", id: 1))
            try await wait { !actions.busy }
            try await Task.sleep(for: .milliseconds(15))
            #expect(harness.operations.isEmpty && harness.checked.isEmpty && harness.requests.count == 1)
        }
    }

    @Test func blockedInvalidOrOfflinePlannerCannotFallBackOrRetry() async throws {
        for response in [GoalReply(error: "offline"), GoalReply(error: "timeout"), GoalReply(action: "blocked"),
                         GoalReply(action: "click", id: 9), GoalReply(action: "done")] {
            let harness = GoalHarness(), actions = harness.start()
            defer { actions.end() }
            harness.single = response
            ask(actions)
            try await wait { actions.phase == .ready }
            #expect(harness.requests.count == 1 && harness.operations.isEmpty && harness.review.previews.isEmpty)
        }
    }

    @Test func gateVetoAndUnsafeSpeechCannotMutate() async throws {
        let harness = GoalHarness(), actions = harness.start()
        defer { actions.end() }
        actions.speechBegan()
        actions.receive("Delete everything", correction: false)
        #expect(actions.phase == .ready && harness.surface.captures == 0)
        harness.allow = false
        ask(actions)
        try await wait { actions.phase == .ready }
        #expect(harness.labels == ["search field"] && harness.operations.isEmpty && harness.requests.count == 1)
    }

    @Test func interruptionDuringTypingNeverSubmitsOrAppends() async throws {
        let harness = GoalHarness(), actions = harness.start()
        defer { actions.end() }
        harness.interruptTyping = { [weak actions] in actions?.speechBegan() }
        ask(actions)
        try await wait { actions.phase == .hearing }
        actions.receive("Actually, find green hills", correction: true)
        #expect(actions.phase == .ready && harness.operations.count == 2 && harness.requests.count == 2)
        #expect(actions.status.contains("stays in place"))
    }
}
