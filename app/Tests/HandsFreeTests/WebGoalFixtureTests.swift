import AppKit
import Testing
@testable import FreefallClient
@testable import FreefallHandsFree

/// Run only via scripts/test_handsfree_web.sh. Each case gets its own Chrome
/// process, profile and local page. Never connect to an existing browser.
@MainActor @Suite(.serialized) struct WebGoalFixtureTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FREEFALL_WEB_FIXTURE"] == "1"))
    func spokenWebGoals() async throws {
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
            try await runSearch(page: page, voice: URL(fileURLWithPath: dir), interrupt: interrupt)
        }
    }

    private func runSearch(page: String, voice: URL, interrupt: Bool) async throws {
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
                  window.title.contains("Fieldguide — Search") else { continue }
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
        let title = "Fieldguide — Results for " + (interrupt ? "green hills" : "blue sky")

        @MainActor func current() -> Bool {
            guard child.isRunning, child.processIdentifier == pid, fixture.id == pid,
                  let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier == pid,
                  front.bundleIdentifier == fixture.bundleID,
                  front.executableURL?.resolvingSymlinksInPath() == executable.resolvingSymlinksInPath(),
                  capture.isFrontmost(fixture), app.pid == pid, app.attr(kAXFrontmostAttribute) as? Bool == true,
                  let window = app.node(kAXFocusedWindowAttribute), window.pid == pid else { return false }
            return window.title.contains("Fieldguide — Search") || window.title.lowercased().contains(title.lowercased())
        }

        @MainActor func document() -> AXNode? {
            guard current(), let window = app.node(kAXFocusedWindowAttribute),
                  let web = window.first(maxNodes: 500, where: { $0.role == "AXWebArea" }),
                  web.pid == pid, (web.attr("AXURL") as? URL)?.absoluteString == page else { return nil }
            return web
        }

        @MainActor func searchControl(field: Bool) -> AXNode? {
            document()?.first(maxNodes: 80) { node in
                guard node.pid == pid && (node.title == "Search" || node.label == "Search") else { return false }
                if !field { return node.role == "AXButton" }
                return ["AXTextField", "AXSearchField"].contains(node.role) && node.string("AXDOMIdentifier") == "q"
            }
        }

        try await Task.sleep(for: .milliseconds(600))
        try #require(current())
        let review = ReviewProbe(panel: nil)
        var services = ActionServices.local(checkout: root)
        let planner = services.plan
        var decisions: [String] = []
        services.plan = { request in
            let task = request.task.lowercased().trimmingCharacters(in: .punctuationCharacters)
            guard document() != nil, ["show me results for blue sky", "find green hills"].contains(task),
                  request.controls.allSatisfy({ ["search button", "search field"].contains($0.label) })
            else { return GoalReply(error: "invalid") }
            if request.history.last?.action == "type" {
                #expect(request.controls.contains { $0.label == "search field" && $0.focused && !$0.empty } &&
                             request.controls.contains { $0.label == "search button" },
                             "Expected a focused query and an eligible Search button after typing.")
            }
            let reply = await planner(request)
            decisions.append(reply.action ?? reply.error ?? "invalid")
            return reply
        }

        let resolve = services.resolve
        services.resolve = { intent, target, source, frame, context in
            guard current(), target == fixture, source === capture, context.automatic,
                  context.hint == nil, let choice = context.goalControl, frame.cropped, frame.windows == 1,
                  capture.isCurrent(fixture, frame: frame) else { throw ScopedActionError.changed }
            let field: Bool
            switch intent {
            case .click("search field"): field = true
            case .click("search button"): field = false
            case .type(let text) where text.lowercased() == (interrupt ? "green hills" : "blue sky"): field = true
            default: throw ScopedActionError.blocked
            }
            guard let node = searchControl(field: field) else { throw ScopedActionError.changed }
            let action = try await resolve(intent, target, source, frame, context)
            guard choice.label == (field ? "search field" : "search button"), current(),
                  node.frame?.contains(action.point) == true, capture.isCurrent(fixture, frame: frame) else {
                throw ScopedActionError.changed
            }
            return action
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
            try #require(current())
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
            try #require(current() && reached(), "Web goal stopped after \(decisions). \(actions.status)")
        }

        try await speak("goal")
        if interrupt {
            try await wait(.acting)
            try await speak("stop")
            try await wait(.ready)
            try #require(actions.completedSteps == 0 &&
                         app.node(kAXFocusedWindowAttribute)?.title.contains("Fieldguide — Search") == true)
            try await speak("goal")
            try await wait(.planning, steps: 1)
            let field = try #require(searchControl(field: true))
            try #require(decisions.last == "click" && field.attr(kAXNumberOfCharactersAttribute) as? Int == 0)
            try await speak("correction")
        }
        try await wait(.ready)
        try #require(decisions.suffix(4) == ["click", "type", "click", "done"] && review.previews.isEmpty,
                     "Unexpected web history \(decisions). \(actions.status)")
        try #require(app.node(kAXFocusedWindowAttribute)?.title.lowercased().contains(title.lowercased()) == true)
    }
}
