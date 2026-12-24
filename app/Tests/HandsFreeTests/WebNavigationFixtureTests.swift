import AppKit
import Testing
@testable import FreefallClient
@testable import FreefallHandsFree

/// Run only via scripts/test_handsfree_web.sh navigation. Each case gets its own Chrome
/// process, profile and local page. Never connect to an existing browser.
@MainActor @Suite(.serialized) struct WebNavigationFixtureTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FREEFALL_WEB_NAVIGATION_FIXTURE"] == "1"))
    func spokenWebNavigation() async throws {
        _ = NSApplication.shared
        // Run as a regular macOS client, like the packaged app.
        _ = NSApp.setActivationPolicy(.regular)
        try #require(CGPreflightScreenCaptureAccess() && AXIsProcessTrusted())
        let env = ProcessInfo.processInfo.environment
        let dir = try #require(env["FREEFALL_WEB_WAV_DIR"])
        let page = try #require(env["FREEFALL_WEB_FIXTURE_URL"])
        let port = try #require(URL(string: page)?.port)
        try #require(port > 1023 && port <= 65535 && page == "http://127.0.0.1:\(port)/")
        for interrupt in [false, true] {
            try await navigate(base: page, voice: URL(fileURLWithPath: dir), interrupt: interrupt)
        }
    }

    private func navigate(base: String, voice: URL, interrupt: Bool) async throws {
        let page = base + "explore"
        let titles = [page: "Fieldguide — Explore the range", base + "mountains": "Fieldguide — Mountain trails",
                      base + "summit": "Fieldguide — Summit guide"]
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let executable = URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
        let profile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let child = Process()
        defer {
            if child.isRunning { child.terminate(); child.waitUntilExit() }
            try? FileManager.default.removeItem(at: profile)
        }
        child.executableURL = executable
        child.arguments = ["--user-data-dir=\(profile.path)", "--no-first-run", "--no-default-browser-check",
                           "--disable-sync", "--disable-background-networking", "--disable-extensions",
                           "--window-size=1060,780", page]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        let pid = child.processIdentifier
        let app = AXNode.application(pid: pid)
        let capture = HandsFreeGuideCapture()
        defer { capture.cancel() }
        var launched: GuideTarget?
        let deadline = ContinuousClock.now + .seconds(25)
        var requestedFocus = false
        defer { SecureFieldMask.restoreManualAccessibility() }
        var stage = "launch"
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(120))
            guard child.isRunning else { break }
            guard let running = NSRunningApplication(processIdentifier: pid),
                  running.bundleIdentifier == "com.google.Chrome", running.isFinishedLaunching,
                  running.executableURL?.resolvingSymlinksInPath() == executable.resolvingSymlinksInPath()
            else { continue }
            stage = "local document"
            // Let Chrome expose the active document lazily, as in the app.
            // Chrome may populate AXFocusedWindow before AXWindows.
            guard let window = app.node(kAXFocusedWindowAttribute), window.pid == pid,
                  window.title.contains("Fieldguide — Explore the range") else { continue }
            WebGoalPage.requestDocument(app)
            SecureFieldMask.enableManualAccessibility(pid: pid)
            stage = running.isActive ? "page accessibility" : "browser activation"
            guard let web = window.first(maxNodes: 500, where: { $0.role == "AXWebArea" }) else {
                try await Task.sleep(for: .milliseconds(680))
                continue
            }
            stage = "page URL"
            guard web.pid == pid, (web.attr("AXURL") as? URL)?.absoluteString == page else { continue }
            stage = "foreground"
            if !running.isActive && !requestedFocus {
                requestedFocus = true
                NSApp.yieldActivation(to: running)
                running.activate(options: [])
                app.set(kAXFrontmostAttribute, kCFBooleanTrue)
                window.perform(kAXRaiseAction)
                continue
            }
            guard running.isActive else { continue }
            stage = "window identity"
            guard let match = HandsFreeGuideCapture.availableTargets().first(where: {
                $0.id == pid && $0.bundleID == "com.google.Chrome"
            }), capture.isFrontmost(match) else { continue }
            launched = match
            break
        }
        let fixture = try #require(launched, "Disposable Chrome did not pass the \(stage) check.")

        @MainActor func current() -> (address: String, root: AXNode)? {
            guard child.isRunning, child.processIdentifier == pid, fixture.id == pid,
                  let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier == pid,
                  front.bundleIdentifier == fixture.bundleID,
                  front.executableURL?.resolvingSymlinksInPath() == executable.resolvingSymlinksInPath(),
                  capture.isFrontmost(fixture), app.pid == pid, app.attr(kAXFrontmostAttribute) as? Bool == true,
                  let window = app.node(kAXFocusedWindowAttribute), window.pid == pid,
                  let web = window.first(maxNodes: 500, where: { $0.role == "AXWebArea" }), web.pid == pid,
                  let address = (web.attr("AXURL") as? URL)?.absoluteString, let title = titles[address],
                  window.title.contains(title) else { return nil }
            return (address, web)
        }

        let mountain = "link: mountain trails", summit = "link: summit guide"
        let goal = "scroll down and open mountain trails then open the summit guide"
        let replacement = "open mountain trails"
        let links = [page: (mountain, base + "mountains"), base + "mountains": (summit, base + "summit")]

        try await Task.sleep(for: .milliseconds(600))
        try #require(current()?.address == page)
        let review = ReviewProbe(panel: nil)
        var services = ActionServices.local(checkout: root)
        let planner = services.plan
        var decisions: [String] = []
        var commits: [String] = []
        var correcting = false
        services.plan = { request in
            let task = request.task.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
            guard let doc = current(), task == (correcting ? replacement : goal),
                  request.controls.allSatisfy({
                      $0.label == links[doc.address]?.0 || ["scroll down", "scroll up"].contains($0.label)
                  }) else { return GoalReply(error: "invalid") }
            if correcting && request.history.isEmpty {
                #expect(doc.address == page && commits == ["scroll down"])
            }
            let reply = await planner(request)
            decisions.append(reply.action ?? reply.error ?? "invalid")
            return reply
        }

        let resolve = services.resolve
        services.resolve = { intent, target, source, frame, context in
            guard let doc = current(), target == fixture, source === capture, context.automatic,
                  context.hint == nil, let choice = context.goalControl, frame.cropped, frame.windows == 1,
                  capture.isCurrent(fixture, frame: frame) else { throw ScopedActionError.changed }
            let action = try await resolve(intent, target, source, frame, context)
            guard current()?.address == doc.address, doc.root.frame?.contains(action.point) == true,
                  capture.isCurrent(fixture, frame: frame) else { throw ScopedActionError.changed }
            switch intent {
            case .scroll(.down) where choice.label == "scroll down" && doc.address == page && commits.isEmpty:
                break
            case .click(let label):
                guard let (name, destination) = links[doc.address], choice.label == name, label == name,
                      let link = doc.root.first(maxNodes: 80, where: {
                          $0.pid == pid && $0.role == "AXLink" &&
                            ($0.attr("AXURL") as? URL)?.absoluteString == destination
                      }), link.frame?.contains(action.point) == true else { throw ScopedActionError.changed }
            default: throw ScopedActionError.blocked
            }
            // Record actual dispatch separately from planner proposals. A
            // correction must replace the old, still previewing proposal.
            let replacementTurn = correcting
            return ResolvedAction(point: action.point, label: action.label, nativePlan: action.nativePlan) { valid, progress in
                guard valid(), current()?.address == doc.address, replacementTurn == correcting,
                      !interrupt || (choice.label != summit && (choice.label != mountain || replacementTurn))
                else {
                    Issue.record("Unexpected dispatch after interruption")
                    throw ScopedActionError.changed
                }
                commits.append(choice.label)
                return try await action.commit(valid, progress)
            }
        }
        services.locate = { _ in
            Issue.record("A web goal reached visual lookup")
            return GuideReply(error: "denied")
        }
        let actions = DesktopActions(services: services, capture: capture, review: review, desktopUI: true)
        let session = VoiceSession(runner: TurnRunner(), mic: NoCapture(), checkout: root, actions: actions)
        session.mode = .goals
        defer { session.disarm() }
        try await session.controller.checkHealth()
        actions.begin(fixture, automatic: true, goals: true)
        try #require(actions.checkFocus() && actions.entered)

        @MainActor func speak(_ clip: String) async throws {
            try #require(current() != nil)
            for data in try HandsFreePipelineTests().packets(voice.appendingPathComponent(clip + ".wav")) {
                session.controller.push(data)
                let deadline = ContinuousClock.now + .seconds(2)
                while session.controller.isClassifying && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(1))
                }
                try #require(!session.controller.isClassifying)
            }
        }
        @MainActor func wait(_ phase: DesktopActions.Phase, steps: Int? = nil) async throws {
            let deadline = ContinuousClock.now + .seconds(78)
            func reached() -> Bool { actions.phase == phase && (steps == nil || steps == actions.completedSteps) }
            while actions.entered && !reached() && actions.phase != .ready && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(15))
            }
            try #require(current() != nil && reached(), "Navigation stopped after \(decisions). \(actions.status)")
        }

        try await speak("goal")
        if interrupt {
            try await wait(.acting, steps: 0)
            try await speak("stop")
            try await wait(.ready)
            try #require(actions.entered && commits.isEmpty && decisions == ["scroll"] && current()?.address == page)
            decisions.removeAll()
            try await speak("goal")
            try await wait(.acting, steps: 1)
            try #require(commits == ["scroll down"] && decisions == ["scroll", "click"] && current()?.address == page)
            correcting = true
            try await speak("correction")
        }
        try await wait(.ready)
        // The replacement asks for one exact link. After verification
        // there must be no fourth observation or extra planner request.
        let expected = interrupt ? ["scroll", "click", "click"] : ["scroll", "click", "click", "done"]
        try #require(actions.entered && review.previews.isEmpty && decisions == expected,
                     "Unexpected navigation decisions \(decisions). \(actions.status)")
        try #require(commits == (interrupt ? ["scroll down", mountain] : ["scroll down", mountain, summit]))
        try #require(actions.completedSteps == (interrupt ? 1 : 3))
        try #require(current()?.address == base + (interrupt ? "mountains" : "summit"))
    }
}
