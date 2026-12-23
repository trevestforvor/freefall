import AppKit
import FreefallCore
import Testing
@testable import FreefallClient
@testable import FreefallHandsFree

/// Explicit opt-in grants the harness approval for these fixed fixture operations only.
/// The child has no data or network access requirements. No input events are posted.
@Suite(.serialized) struct ActionFixtureTests {
    static let optedIn = ProcessInfo.processInfo.environment["FREEFALL_ACTION_FIXTURE"] == "1"

    @MainActor @Test(.enabled(if: ActionFixtureTests.optedIn))
    func approvedSearchAndInterruptedInsertion() async throws {
        _ = NSApplication.shared
        try #require(CGPreflightScreenCaptureAccess() && AXIsProcessTrusted())
        try await exercise(interrupt: false)
        // Fresh field, empty selection and no possibility of reusing the previous ticket.
        try await exercise(interrupt: true)
    }

    @MainActor @Test(.enabled(if: ActionFixtureTests.optedIn &&
        ProcessInfo.processInfo.environment["FREEFALL_ACTION_WAV_DIR"] != nil))
    func spokenCorrectionApprovalAndStop() async throws {
        _ = NSApplication.shared
        try #require(CGPreflightScreenCaptureAccess() && AXIsProcessTrusted())
        let dir = try #require(ProcessInfo.processInfo.environment["FREEFALL_ACTION_WAV_DIR"])
        let voice = URL(fileURLWithPath: dir, isDirectory: true)
        try await exercise(interrupt: false, voice: voice)
        try await exercise(interrupt: true, voice: voice)
    }

    @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["FREEFALL_SEQUENCE_FIXTURE"] == "1" &&
        ProcessInfo.processInfo.environment["FREEFALL_SEQUENCE_WAV_DIR"] != nil))
    func spokenSequencesStopAndCorrect() async throws {
        _ = NSApplication.shared
        try #require(CGPreflightScreenCaptureAccess() && AXIsProcessTrusted())
        let dir = try #require(ProcessInfo.processInfo.environment["FREEFALL_SEQUENCE_WAV_DIR"])
        let voice = URL(fileURLWithPath: dir, isDirectory: true)
        try await exercise(interrupt: false, voice: voice, automatic: true)
        try await exercise(interrupt: true, voice: voice, automatic: true)
    }

    /// The opt-in worker can see this disposable fixture only. No microphone,
    /// other app, arbitrary transcript, alternate provider or review callback.
    @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["FREEFALL_GOAL_FIXTURE"] == "1" &&
        ProcessInfo.processInfo.environment["FREEFALL_GOAL_WAV_DIR"] != nil))
    func spokenGlimmerGoals() async throws {
        _ = NSApplication.shared
        try #require(CGPreflightScreenCaptureAccess() && AXIsProcessTrusted())
        let dir = try #require(ProcessInfo.processInfo.environment["FREEFALL_GOAL_WAV_DIR"])
        let voice = URL(fileURLWithPath: dir, isDirectory: true)
        try await exercise(interrupt: false, voice: voice, automatic: true, goals: true)
        try await exercise(interrupt: true, voice: voice, automatic: true, goals: true)
    }

    @MainActor private func exercise(interrupt: Bool, voice: URL? = nil, automatic: Bool = false,
                                     goals: Bool = false) async throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let root = folder.deletingLastPathComponent()
        let exe = folder.appendingPathComponent("build/HandsFreeFixture.app/Contents/MacOS/FixtureApp")
        let child = Process()
        child.executableURL = exe
        child.environment = ["FIXTURE_ACTIVATE": "1", "PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory()]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        let pid = child.processIdentifier
        let capture = HandsFreeGuideCapture()
        defer { capture.cancel() }
        var found: GuideTarget?
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(100))
            guard child.isRunning else { break }
            if let match = HandsFreeGuideCapture.availableTargets().first(where: {
                $0.id == pid && $0.bundleID == "ai.freefall.fixture" && capture.isFrontmost($0)
            }) { found = match; break }
        }
        let fixture = try #require(found)
        let app = AXNode.application(pid: pid)
        let backend = HandsFreeActionBackend()

        @MainActor func current() -> Bool {
            guard child.isRunning, child.processIdentifier == pid, fixture.id == pid,
                  fixture.bundleID == "ai.freefall.fixture",
                  let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier == pid,
                  front.bundleIdentifier == fixture.bundleID,
                  front.executableURL?.resolvingSymlinksInPath().path == exe.resolvingSymlinksInPath().path,
                  capture.isFrontmost(fixture), app.pid == pid,
                  app.attr(kAXFrontmostAttribute) as? Bool == true,
                  app.node(kAXFocusedWindowAttribute)?.pid == pid else { return false }
            return true
        }

        @MainActor func control(_ id: String) -> AXNode? {
            guard current(), let window = app.node(kAXFocusedWindowAttribute), window.pid == pid else { return nil }
            return window.first(maxNodes: 100) { $0.pid == pid && $0.identifier == id }
        }

        @MainActor func matches(_ id: String, _ expected: String) -> Bool {
            guard let node = control(id) else { return false }
            if id == "search-field" { return node.value == expected }
            return node.value == expected || node.title == expected || node.label == expected
        }

        @MainActor func approved(_ intent: ScopedIntent) async throws -> PreparedAction {
            try #require(current())
            let frame = try await capture.capture(fixture)
            try #require(current() && frame.cropped && frame.windows == 1 && capture.isCurrent(fixture, frame: frame))
            let plan = try await backend.prepare(intent, target: fixture, capture: capture, frame: frame, hint: nil)
            let id: String
            switch intent {
            case .click("Search field"), .type("blue sky"), .type("orange blossom"): id = "search-field"
            case .click("Search"): id = "search-button"
            default: throw ScopedActionError.blocked
            }
            try #require(control(id)?.frame?.contains(plan.point) == true)
            let request = try #require(ActionGateRequest(intent, label: plan.label, point: plan.point, frame: frame))
            let allowed = await GuideWorker(root: root).allowsReview(request)
            try #require(allowed && current() && capture.isCurrent(fixture, frame: frame))
            try #require(control(id)?.frame?.contains(plan.point) == true)
            return plan
        }

        try await Task.sleep(for: .milliseconds(500))
        try #require(current() && matches("result-label", "No search yet"))
        if !automatic {
            let focus = try await approved(.click("Search field"))
            let focusCount = try await backend.perform(focus) { current() }
            try #require(focusCount == 1)
            try await Task.sleep(for: HandsFreeActionBackend.settleTime)
            for _ in 0..<20 where app.focused?.identifier != "search-field" {
                try await Task.sleep(for: .milliseconds(50))
                try #require(current())
            }
            try #require(current() && app.focused?.identifier == "search-field")
        }

        if let voice {
            let review = ReviewProbe(panel: automatic ? nil : ActionReview())
            var services = ActionServices.local(checkout: root)
            var decisions: [String] = []
            if goals {
                let planner = services.plan
                services.plan = { request in
                    let task = request.task.lowercased().trimmingCharacters(in: .punctuationCharacters)
                    guard current(), ["show me results for blue sky", "find green hills"].contains(task),
                          request.controls.allSatisfy({ ["search button", "search field"].contains($0.label) })
                    else { return GoalReply(error: "invalid") }
                    let reply = await planner(request)
                    decisions.append(reply.action ?? reply.error ?? "invalid")
                    return reply
                }
            }
            if automatic {
                // Never allow an unexpected transcript to target anything
                // beyond the fixed controls in this fresh child process.
                let resolve = services.resolve
                services.resolve = { intent, target, source, frame, context in
                    guard current(), target == fixture, source === capture, context.automatic, context.hint == nil,
                          (context.goalControl != nil) == goals,
                          frame.cropped, frame.windows == 1, capture.isCurrent(fixture, frame: frame) else {
                        throw ScopedActionError.changed
                    }
                    let id: String
                    switch intent {
                    case .click(let name) where name.lowercased() == "search field":
                        id = "search-field"
                    case .click(let name) where ["search", "search button"].contains(name.lowercased()):
                        id = "search-button"
                    case .type(let literal) where ["blue sky", "green hills"].contains(literal.lowercased()):
                        guard app.focused?.identifier == "search-field" else { throw ScopedActionError.changed }
                        id = "search-field"
                    default: throw ScopedActionError.blocked
                    }
                    let action = try await resolve(intent, target, source, frame, context)
                    guard current(), capture.isCurrent(fixture, frame: frame),
                          control(id)?.frame?.contains(action.point) == true else { throw ScopedActionError.changed }
                    return action
                }
                services.locate = { _ in
                    Issue.record("An automatic fixture request reached visual lookup")
                    return GuideReply(error: "denied")
                }
            }
            let actions = DesktopActions(services: services, capture: capture, review: review, desktopUI: true)
            let session = VoiceSession(runner: TurnRunner(), mic: NoCapture(), checkout: root, actions: actions)
            session.mode = goals ? .goals : .actions
            defer { session.disarm() }
            try await session.controller.checkHealth()
            actions.begin(fixture, automatic: automatic, goals: goals)
            try #require(actions.checkFocus() && actions.entered)

            @MainActor func wait(_ predicate: () -> Bool) async throws {
                let deadline = ContinuousClock.now + .seconds(10)
                while !predicate() && actions.entered && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                try #require(current() && predicate(), "Fixture action failed after \(review.previews.count) previews, \(actions.completedSteps) of \(actions.totalSteps) steps. \(actions.status)")
            }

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

            if goals {
                @MainActor func goalPhase(_ phase: DesktopActions.Phase) async throws {
                    let deadline = ContinuousClock.now + .seconds(78)
                    while actions.entered && actions.phase != phase && actions.phase != .ready &&
                            ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(15))
                    }
                    try #require(current() && actions.phase == phase,
                                 "Goal stopped after \(decisions). \(actions.status)")
                }
                try await speak("goal")
                if interrupt {
                    try await goalPhase(.acting)
                    try await speak("stop")
                    try await goalPhase(.ready)
                    try #require(matches("search-field", "") && matches("result-label", "No search yet"))
                    try await speak("goal")
                    try await goalPhase(.acting)
                    if decisions.last == "click" {
                        // Let the first click land. Replace the goal while the
                        // next step is pending, before it can insert any text.
                        try await wait { actions.completedSteps == 1 && actions.phase == .planning }
                        try #require(app.focused?.identifier == "search-field" && matches("search-field", ""))
                    }
                    try await speak("correction")
                }
                try await goalPhase(.ready)
                try #require(actions.completedSteps >= 2 && actions.completedSteps <= 3 &&
                             decisions.last == "done" && decisions.suffix(3) == ["type", "click", "done"],
                             "Unexpected goal history \(decisions). \(actions.status)")
                let literal = try #require(control("search-field")?.value)
                try #require(literal.lowercased() == (interrupt ? "green hills" : "blue sky"))
                try #require(matches("result-label", "Results for " + literal))
                try #require(review.previews.isEmpty && matches("send-state", "Not sent"))
                return
            }

            if automatic {
                // No approved() setup or review callbacks. The first native
                // field focus must come from Silero, Phonon and the controller.
                @MainActor func afterFocus() async throws {
                    try await wait {
                        actions.totalSteps == 3 && actions.completedSteps == 1 && actions.phase == .acting
                    }
                    try #require(app.focused?.identifier == "search-field" && matches("search-field", ""))
                    try #require(matches("result-label", "No search yet") && review.previews.isEmpty)
                }
                if interrupt {
                    try await speak("chain")
                    try await afterFocus()
                    try await speak("stop")
                    try await wait { actions.phase == .ready }
                    try await Task.sleep(for: .milliseconds(850))
                    try #require(matches("search-field", "") && matches("result-label", "No search yet"))
                }

                try await speak("search")
                if interrupt {
                    try await afterFocus()
                    try await speak("correction")
                }
                try await wait { actions.phase == .ready && actions.completedSteps == 3 }
                let literal = try #require(control("search-field")?.value)
                try #require(literal.lowercased() == (interrupt ? "green hills" : "blue sky"))
                try #require(matches("result-label", "Results for " + literal))
                try #require(actions.totalSteps == 3 && review.previews.isEmpty)
                if !interrupt {
                    // A second search cannot append to or replace the first
                    // query, even if focusing the field auto-selects it.
                    try await speak("search")
                    try await wait { actions.phase == .ready && actions.totalSteps == 3 }
                    try #require(actions.completedSteps == 1 && matches("search-field", literal))
                    try #require(matches("result-label", "Results for " + literal))
                }
                try #require(matches("send-state", "Not sent") && control("confirm-send") == nil)
                return
            }

            // Exercise the real panel and button without moving the system
            // pointer or posting events. Only the test process sees these.
            @MainActor func approve(_ title: String, id: String, interruptTyping: Bool = false) async throws {
                try await Task.sleep(for: .milliseconds(520))
                try #require(current() && actions.checkFocus() && actions.phase == .reviewing)
                let preview = try #require(review.previews.last)
                try #require(control(id)?.frame?.contains(preview.point) == true)
                @MainActor func find(_ view: NSView) -> NSButton? {
                    if let button = view as? NSButton, button.title == title { return button }
                    for child in view.subviews {
                        if let match = find(child) { return match }
                    }
                    return nil
                }
                let buttons = NSApp.windows.filter(\.isVisible).compactMap(\.contentView).compactMap { find($0) }
                try #require(buttons.count == 1)
                let button = try #require(buttons.first)
                let window = try #require(button.window)
                let point = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
                let screen = window.convertPoint(toScreen: point)
                let height = try #require(NSScreen.screens.first?.frame.height)
                try #require(review.contains(CGPoint(x: screen.x, y: height - screen.y)))
                for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = try #require(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                    window.sendEvent(event)
                }
                try #require(!review.visible, "The approval button did not accept a fresh click")
                if interruptTyping {
                    try await wait { (control(id)?.value ?? "").count >= 6 }
                    try #require(actions.phase == .acting)
                    try await speak("stop")
                }
                try await wait { actions.phase == .ready }
            }

            if interrupt {
                try await speak("longer")
                try await wait { review.previews.count == 1 }
                guard case .type(let literal) = review.previews[0].intent else { throw ScopedActionError.blocked }
                try #require(literal.lowercased() == "meeting tomorrow at noon near the library and the coffee shop")
                try await approve("Insert once", id: "search-field", interruptTyping: true)
                let prefix = try #require(control("search-field")?.value)
                try #require(!prefix.isEmpty && literal.hasPrefix(prefix) && prefix.count < literal.count)
                try await Task.sleep(for: .milliseconds(350))
                try #require(matches("search-field", prefix) && matches("result-label", "No search yet"))
                return
            }

            try await speak("type")
            try await wait { review.previews.count == 1 }
            guard case .type(let first) = review.previews[0].intent else { throw ScopedActionError.blocked }
            try #require(first.lowercased() == "blue sky")
            try await speak("correction")
            try await wait { review.previews.count == 2 }
            guard case .type(let correction) = review.previews[1].intent else { throw ScopedActionError.blocked }
            try #require(correction.lowercased() == "green hills")
            try #require(matches("search-field", "") && matches("result-label", "No search yet"))
            try await approve("Insert once", id: "search-field")
            try #require(matches("search-field", correction), "\(actions.status)")
            try await speak("click")
            try await wait { review.previews.count == 3 }
            try await speak("stop")
            try await wait { actions.phase == .ready && !review.visible }
            try #require(matches("result-label", "No search yet"))
            try await speak("click")
            try await wait { review.previews.count == 4 }
            guard case .click(let label) = review.previews[3].intent else { throw ScopedActionError.blocked }
            try #require(label.lowercased() == "search button")
            try await approve("Click once", id: "search-button")
            try #require(matches("result-label", "Results for " + correction), "\(actions.status)")
            try #require(matches("send-state", "Not sent"))
            return
        }

        let typing = try await approved(.type(interrupt ? "orange blossom" : "blue sky"))
        if interrupt {
            var progress = [Int]()
            backend.progress = { progress.append($0) }
            do {
                _ = try await backend.perform(typing) { current() && progress.isEmpty }
                Issue.record("Insertion continued after the first chunk")
            } catch ScopedActionError.interrupted {}
            backend.progress = nil
            try #require(progress == [6])
            try await Task.sleep(for: .milliseconds(250))
            try #require(matches("search-field", "orange") && matches("result-label", "No search yet"))
            return
        }

        let count = try await backend.perform(typing) { current() }
        try #require(count == 8 && matches("search-field", "blue sky"))
        do {
            _ = try await backend.perform(typing) { current() }
            Issue.record("An already consumed typing ticket ran twice")
        } catch ScopedActionError.interrupted {}
        try #require(matches("search-field", "blue sky"))
        try await Task.sleep(for: HandsFreeActionBackend.settleTime)
        let search = try await approved(.click("Search"))
        let pressed = try await backend.perform(search) { current() }
        try #require(pressed == 1)
        for _ in 0..<20 where !matches("result-label", "Results for blue sky") {
            try await Task.sleep(for: .milliseconds(50))
            try #require(current())
        }
        try #require(matches("result-label", "Results for blue sky"))
        try await Task.sleep(for: HandsFreeActionBackend.settleTime)

        let frame = try await capture.capture(fixture)
        try #require(current() && capture.isCurrent(fixture, frame: frame))
        do {
            _ = try await backend.prepare(.click("Send"), target: fixture, capture: capture, frame: frame, hint: nil)
            Issue.record("Send reached action review")
        } catch ScopedActionError.blocked {}
        try #require(matches("send-state", "Not sent") && control("confirm-send") == nil)
    }
}
