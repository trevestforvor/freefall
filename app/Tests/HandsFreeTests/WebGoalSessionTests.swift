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
    var selectedTab: pid_t = 650
    var choices: (() -> [GoalControl])?
    var reply: ((GoalRequest) -> GoalReply)?
    var onCommit: ((ScopedIntent) -> Void)?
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
                               root: AXUIElementCreateApplication(tab), address: address, viewport: rect,
                               tab: AXUIElementCreateApplication(selectedTab))
        if waitForRead {
            waitForRead = false
            await withCheckedContinuation { readPending = $0 }
        }
        return page
    }

    func start() -> DesktopActions {
        let services = ActionServices(resolve: { [self] intent, app, _, frame, context in
            #expect(app == target && context.automatic)
            let choice = try #require(context.goalControl)
            let point = frame.mapping.toGlobal(Double(choice.x), Double(choice.y))
            return ResolvedAction(point: CGPoint(x: point.x, y: point.y), label: choice.label) { valid, _ in
                try #require(valid())
                self.commits.append(intent)
                self.onCommit?(intent)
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
            if let choices { return choices() }
            return empty ? [] : [GoalControl(id: 1, label: "grid view button", x: 260, y: 300,
                                              focused: false, empty: false)]
        }, plan: { [self] request in
            requests.append(request)
            if waitForPlan {
                waitForPlan = false
                return await withCheckedContinuation { planPending = $0 }
            }
            if let reply { return reply(request) }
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

    private func choice(_ name: String, destination: String? = nil) -> GoalControl {
        var control = GoalControl(id: 1, label: name, x: 260, y: 300, focused: false, empty: false)
        control.destination = destination.flatMap { URL(string: $0) }
        return control
    }

    @Test func navigationRequiresAnAutomaticBrowserGoalAndMatchingChoice() async throws {
        let h = PageHarness(), capture = h.surface.source()
        let services = ActionServices(resolve: { _, _, _, _, _ in
            Issue.record("An unauthorized navigation reached the resolver")
            throw ActionFailure.denied
        }, allows: { _ in true }, locate: { _ in GuideReply(error: "invalid") })
        for target in [h.target, h.surface.target] {
            let frame = try await capture.capture(target)
            for intent: ScopedIntent in [.click("link: trails"), .scroll(.down)] {
                let valid = choice(intent == .scroll(.down) ? "scroll down" : "link: trails")
                for automatic in [true, false] {
                    for control in [nil, valid, choice("grid view button")] {
                        if target.usesWebGoals && automatic && control?.label == valid.label { continue }
                        await #expect(throws: ActionFailure.denied) {
                            try await services.prepare(intent, target: target, capture: capture, frame: frame,
                                                       automatic: automatic, goalControl: control)
                        }
                    }
                }
            }
        }
    }

    @Test func scrollAndTwoLinksStayInOneGoalWithFreshFrames() async throws {
        let h = PageHarness()
        let mountain = "https://catalog.invalid/mountains", summit = "https://catalog.invalid/summit"
        let routes = [choice("scroll down"), choice("link: mountain trails", destination: mountain),
                      choice("link: summit guide", destination: summit)]
        h.choices = { [unowned h] in h.commits.count < routes.count ? [routes[h.commits.count]] : [] }
        h.reply = { request in
            guard let first = request.controls.first else { return GoalReply(action: "done") }
            return GoalReply(action: first.label == "scroll down" ? "scroll" : "click", id: 1)
        }
        h.onCommit = { [unowned h] intent in
            if case .click = intent {
                h.address = h.commits.count == 2 ? mountain : summit
                h.tab += 1
            }
        }
        let actions = h.start()
        defer { actions.end() }
        actions.speechBegan()
        actions.receive("Scroll down and open Mountain trails then Summit guide", correction: false)
        try await wait { actions.phase == .ready }
        #expect(h.sessions == 1 && actions.completedSteps == 3 && h.surface.captures == 4)
        #expect(h.commits == [.scroll(.down), .click("link: mountain trails"), .click("link: summit guide")])
        #expect(h.requests.map { $0.history.count } == [0, 1, 2, 3])
        #expect(h.requests.last?.controls.isEmpty == true)
    }

    @Test func stopAndCorrectionDuringCommittedLinkLoadNeverReplayTheClick() async throws {
        for outcome in ["stop", "correct", "changed tab"] {
            let h = PageHarness()
            let address = "https://catalog.invalid/mountains"
            let link = choice("link: mountain trails", destination: address)
            h.choices = { [unowned h] in h.commits.isEmpty ? [link] : [choice("grid view button")] }
            h.reply = { request in
                GoalReply(action: request.task == "Open Mountain trails" ? "click" : "done",
                          id: request.task == "Open Mountain trails" ? 1 : nil)
            }
            h.onCommit = { [unowned h] _ in
                h.address = address
                h.tab += 1
                h.waitForRead = true
            }
            let actions = h.start()
            defer { actions.end() }
            actions.speechBegan()
            actions.receive("Open Mountain trails", correction: false)
            try await wait { h.readPending != nil }
            actions.speechBegan()
            if outcome == "stop" {
                actions.cancel()
            } else {
                if outcome == "changed tab" { h.selectedTab += 1 }
                actions.receive("Actually, show the grid", correction: true)
            }
            h.readPending?.resume()
            try await wait { actions.phase == (outcome == "changed tab" ? .off : .ready) }
            try await Task.sleep(for: .milliseconds(40))
            #expect(h.sessions == 1 && h.commits == [.click("link: mountain trails")])
            #expect(h.requests.count == (outcome == "correct" ? 2 : 1))
            if outcome == "correct" {
                #expect(h.requests.last?.task == "show the grid" && h.requests.last?.history.isEmpty == true)
            }
        }
    }

    @Test func stopAtVerifiedSingleLinkWithoutSendingTheNewPageToThePlanner() async throws {
        let h = PageHarness()
        let destination = "https://catalog.invalid/mountains"
        let link = choice("link: mountain trails", destination: destination)
        h.choices = { [link] }
        h.reply = { _ in GoalReply(action: "click", id: 1) }
        h.onCommit = { [unowned h] _ in h.address = destination; h.tab += 1 }
        let actions = h.start()
        defer { actions.end() }
        actions.speechBegan()
        actions.receive("Open the Mountain Trails.", correction: false)
        try await wait { actions.phase == .ready }
        #expect(h.commits == [.click("link: mountain trails")])
        #expect(actions.completedSteps == 1 && h.requests.count == 1 && h.surface.captures == 1)
        #expect(actions.status.contains("Opened the requested link"))
    }

    @Test func aCorrectionAfterTypingRequiresAVerifiedNewPage() async throws {
        for navigates in [false, true] {
            let h = PageHarness()
            h.choices = { [unowned h] in
                if h.commits.count == 2 { return [choice("grid view button")] }
                return [GoalControl(id: 1, label: "search field", x: 260, y: 300, focused: true, empty: h.commits.isEmpty),
                        GoalControl(id: 2, label: "search button", x: 360, y: 300, focused: false, empty: false)]
            }
            h.reply = { request in
                if request.task == "show the grid" { return GoalReply(action: "done") }
                return request.history.isEmpty ? GoalReply(action: "type", id: 1, text: "blue sky") :
                    GoalReply(action: "click", id: 2)
            }
            h.onCommit = { [unowned h] intent in
                if case .click = intent {
                    if navigates { h.address += "?q=blue+sky"; h.tab += 1 }
                    h.waitForRead = true
                }
            }
            let actions = h.start()
            defer { actions.end() }
            actions.speechBegan()
            actions.receive("Search for blue sky", correction: false)
            try await wait { h.readPending != nil }
            actions.speechBegan()
            actions.receive("Actually, show the grid", correction: true)
            h.readPending?.resume()
            try await wait { actions.phase == .ready }
            #expect(h.commits == [.type("blue sky"), .click("search button")])
            #expect(h.requests.count == (navigates ? 3 : 2))
            if navigates { #expect(h.requests.last?.task == "show the grid") }
        }
    }
}
