import AppKit
import FreefallCore
import Testing
@testable import FreefallClient
@testable import FreefallHandsFree

/// The handles below are identity tokens only. No AX reads or input.
@MainActor private final class PageHarness {
    let surface = GuideTestSurface()
    let target = GuideTarget(identity: ProcessIdentity(pid: 47, startSec: 11, startUsec: 0),
                             name: "Browser", bundleID: "com.google.Chrome")
    var address = "https://catalog.invalid/search"
    var tab: pid_t = 501
    var rect = CGRect(x: -540, y: 170, width: 470, height: 210)
    var waitForRead = false
    var waitForPlan = false
    var readPending: CheckedContinuation<Void, Never>?
    var planPending: CheckedContinuation<GoalReply, Never>?
    var requests: [GoalRequest] = []
    var commits: [ScopedIntent] = []
    var sessions = 0
    var checks = 0
    var empty = false
    var navigateDuringCapture = false

    func snapshot() async -> WebGoalPage {
        checks += 1
        let page = WebGoalPage(target: target, window: AXUIElementCreateApplication(500),
                               root: AXUIElementCreateApplication(tab), address: address, viewport: rect)
        if waitForRead {
            waitForRead = false
            await withCheckedContinuation { readPending = $0 }
        }
        return page
    }

    func start() -> DesktopActions {
        let services = ActionServices(resolve: { [self] intent, app, _, frame, context in
            #expect(app == target && context.automatic && context.goalControl?.label == "grid view button")
            let point = frame.mapping.toGlobal(260, 300)
            return ResolvedAction(point: CGPoint(x: point.x, y: point.y), label: "grid view button") { valid, _ in
                try #require(valid())
                self.commits.append(intent)
                return 1
            }
        }, allows: { _ in true }, locate: { _ in
            Issue.record("Web goal reached visual lookup")
            return GuideReply(error: "invalid")
        }, preflight: { _ in true }, discover: { _, _, _ in
            Issue.record("Web goal reached native discovery")
            throw ActionFailure.denied
        }, newWebSession: { [self] in
            sessions += 1
            return WebGoalSession { _ in await self.snapshot() }
        }, discoverPage: { [self] app, _, _, page in
            #expect(app == target && page.target == target)
            if navigateDuringCapture { address += "#other" }
            return empty ? [] : [GoalControl(id: 1, label: "grid view button", x: 260, y: 300,
                                              focused: false, empty: false)]
        }, plan: { [self] request in
            requests.append(request)
            if waitForPlan {
                waitForPlan = false
                return await withCheckedContinuation { planPending = $0 }
            }
            return request.history.isEmpty ? GoalReply(action: "click", id: 1) : GoalReply(action: "done")
        })
        let actions = DesktopActions(services: services, capture: surface.source(), review: ReviewProbe(),
                                     firstPause: .zero, stepPause: .zero)
        actions.begin(target, automatic: true, goals: true)
        #expect(actions.checkFocus())
        return actions
    }
}

@MainActor @Suite struct WebGoalSessionTests {
    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }

    private func ask(_ actions: DesktopActions) {
        actions.speechBegan()
        actions.receive("Show my albums as a grid", correction: false)
    }

    @Test func everyRequestUsesOnlyMaskedPageAndFreshChoices() async throws {
        let h = PageHarness(), actions = h.start()
        defer { actions.end() }
        ask(actions)
        try await wait { actions.phase == .ready }
        let expected = try WebGoalFrame.mask(h.surface.frame(), viewport: h.rect)
        #expect(h.requests.count == 2 && h.surface.captures == 2)
        #expect(h.requests.allSatisfy { $0.jpeg == expected.jpeg && $0.controls.count == 1 })
        #expect(h.sessions == 1 && h.checks == 6 && h.commits == [.click("grid view button")])
    }

    @Test func pageChangesWhilePlanningPreventCommitEvenWhenWindowIsUnchanged() async throws {
        for change in ["tab", "url", "viewport"] {
            let h = PageHarness(), actions = h.start()
            defer { actions.end() }
            h.waitForPlan = true
            ask(actions)
            try await wait { h.planPending != nil }
            switch change {
            case "tab": h.tab += 1
            case "url": h.address += "?other"
            default: h.rect.origin.y += 1
            }
            h.planPending?.resume(returning: GoalReply(action: "click", id: 1))
            try await wait { actions.phase == .off }
            #expect(h.requests.count == 1 && h.commits.isEmpty)
        }
    }

    @Test func noFrameLeavesTheMacForAnUnsupportedOrChangedPage() async throws {
        for changed in [false, true] {
            let h = PageHarness(), actions = h.start()
            defer { actions.end() }
            h.empty = !changed
            h.navigateDuringCapture = changed
            ask(actions)
            try await wait { actions.phase == (changed ? .off : .ready) }
            #expect(h.requests.isEmpty && h.commits.isEmpty)
        }
    }

    @Test func delayedReadCannotStealSpeechOrRestartAfterStop() async throws {
        for stop in [false, true] {
            let h = PageHarness(), actions = h.start()
            defer { actions.end() }
            h.waitForRead = true
            ask(actions)
            try await wait { h.readPending != nil }
            actions.speechBegan()
            if stop { actions.cancel() }
            h.readPending?.resume()
            try await Task.sleep(for: .milliseconds(45))
            #expect(actions.phase == (stop ? .ready : .hearing))
            #expect(h.requests.isEmpty && h.surface.captures == 0 && h.commits.isEmpty)
            if !stop {
                actions.receive("Actually, show me grid view", correction: true)
                try await wait { actions.phase == .ready }
                #expect(h.requests.first?.task == "show me grid view" && h.commits.count == 1 && h.sessions == 1)
            }
        }
    }

    @Test func correctionCannotRepinAnotherTab() async throws {
        let h = PageHarness(), actions = h.start()
        defer { actions.end() }
        h.waitForPlan = true
        ask(actions)
        try await wait { h.planPending != nil }
        actions.speechBegan()
        h.tab += 1
        actions.receive("Actually, show me grid view", correction: true)
        h.planPending?.resume(returning: GoalReply(action: "click", id: 1))
        try await wait { actions.phase == .off }
        #expect(h.sessions == 1 && h.requests.count == 1 && h.commits.isEmpty && h.surface.captures == 1)
    }
}
