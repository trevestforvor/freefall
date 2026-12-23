import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallHandsFree

/// Generated controls only. No recognition, network, capture or input.
@MainActor @Suite struct GlimmerGoalPolicyTests {
    private func control(_ label: String, _ id: Int = 1, focused: Bool = false, empty: Bool = false) -> GoalControl {
        GoalControl(id: id, label: label, x: 50 * id, y: 40, focused: focused, empty: empty)
    }

    private func reject(_ goal: GlimmerGoal, _ reply: GoalReply, _ controls: [GoalControl]) {
        #expect(throws: GoalFailure.self) { _ = try goal.decide(reply, controls: controls) }
    }

    @Test func screensGoalsAndCorrectionsBeforePlanning() {
        for task in ["", "  ", "Stop", "YES", "Approve", "Delete a file", "Send this", "Pay for it",
                     "Show my password", "Find 1234", "Run a script", "Open https://example.org",
                     "Find a@b", "Find\nBlue", "Find\u{200B}Blue", String(repeating: "x", count: 301)] {
            #expect(GlimmerGoal(task, correction: false) == nil)
            #expect(GlimmerGoal("Actually, " + task, correction: true) == nil)
        }
        #expect(GlimmerGoal("Find green hills", correction: true) == nil)
        #expect(GlimmerGoal("Actually, Find Green Hills.", correction: true)?.task == "Find Green Hills.")
    }

    @Test func onlyCanonicalCurrentControlsCanBeShared() throws {
        let frame = try GuideTestSurface().frame()
        let goal = try #require(GlimmerGoal("Show the sidebar", correction: false))
        let first = control("show sidebar button")
        let second = control("next button", 2)
        let request = try goal.request(frame, controls: [first, second])
        #expect(request.history.isEmpty && request.controls.map(\.id) == [1, 2])
        let edge = GoalControl(id: 1, label: "next button", x: frame.width, y: 40, focused: false, empty: false)
        for bad in [[edge], [control("send button")], [control("Search field")], [control("editor field")],
                    [control("next button", 0)], [control("next button", 25)], [first, first],
                    [first, control(first.label, 2)], [control("next button", empty: true)],
                    [control("search field", focused: true), control("find field", 2, focused: true)]] {
            #expect(throws: GoalFailure.self) { _ = try goal.request(frame, controls: bad) }
        }
    }

    @Test func absentTargetsAndMalformedRepliesNeverBecomeCommands() throws {
        let goal = try #require(GlimmerGoal("Show the sidebar", correction: false))
        let controls = [control("next button"), control("show sidebar button", 2)]
        let click = GoalReply(action: "click", id: 2)
        let proposal = try goal.decide(click, controls: controls)
        #expect(proposal?.intent == .click("show sidebar button"))
        #expect(proposal?.control.x == 100 && goal.history.isEmpty)
        #expect(try goal.decide(GoalReply(action: "done"), controls: []) == nil)
        reject(goal, click, [])
        reject(goal, click, [controls[0]])
        reject(goal, click, [controls[1], control("back button", 2)])
        reject(goal, GoalReply(action: "click", id: 1), [control("send button")])
        reject(goal, GoalReply(action: "click", id: 1), [control("search field", focused: true)])
        for reply in [GoalReply(), GoalReply(action: "blocked"), GoalReply(action: "done", id: 1),
                      GoalReply(action: "done", text: "click"), GoalReply(action: "click"),
                      GoalReply(action: "click", id: 1, text: "extra"), GoalReply(action: "press", id: 1),
                      GoalReply(action: "click", id: 1, error: "offline")] {
            reject(goal, reply, controls)
        }
    }

    @Test func typingRequiresExactSpeechAndAnEligibleEmptyField() throws {
        let goal = try #require(GlimmerGoal("Find Blue Sky.", correction: false))
        let field = control("search field", focused: true, empty: true)
        let reply = GoalReply(action: "type", id: 1, text: "Blue Sky")
        #expect(try goal.decide(reply, controls: [field])?.intent == .type("Blue Sky"))
        for text in ["", "Blue Sky ", "lue Sky", "Blue Sk", "Green Hills", "BLUE SKY", "Blue\nSky", ".*"] {
            reject(goal, GoalReply(action: "type", id: 1, text: text), [field])
        }
        for target in [control("search field", empty: true), control("search field", focused: true),
                       control("search button"), control("notes field", focused: true, empty: true)] {
            reject(goal, reply, [target])
        }
        let editor = try #require(GlimmerGoal("Write Blue Sky", correction: false))
        reject(editor, reply, [control("email field", focused: true, empty: true)])
        let forbidden = try #require(GlimmerGoal("Find press Enter", correction: false))
        reject(forbidden, GoalReply(action: "type", id: 1, text: "press Enter"), [field])
    }

    @Test func queryFocusRequiresSearchIntentAndAnEmptyField() throws {
        let search = try #require(GlimmerGoal("Find Blue Sky", correction: false))
        let other = try #require(GlimmerGoal("Show the sidebar", correction: false))
        let click = GoalReply(action: "click", id: 1)
        for label in ["search field", "find field", "filter field"] {
            let empty = control(label, empty: true)
            reject(other, click, [empty])
            reject(search, click, [control(label)])
            #expect(try search.decide(click, controls: [empty])?.intent == .click(label))
        }
    }

    @Test func searchCannotSubmitPreexistingOrUnrelatedText() throws {
        for name in ["search", "find"] {
            var goal = try #require(GlimmerGoal("Find Blue Sky", correction: false))
            let button = control(name + " button")
            let field = control(name + " field", 2, focused: true)
            let fresh = control(field.label, 2, focused: true, empty: true)
            let submit = GoalReply(action: "click", id: 1)
            let type = GoalReply(action: "type", id: 2, text: "Blue Sky")
            reject(goal, submit, [button])
            reject(goal, submit, [button, field])
            let proposed = try goal.decide(type, controls: [button, fresh])
            reject(goal, submit, [button, field])
            let insertion = try #require(proposed)
            goal.record(insertion)
            #expect(goal.history == [GoalStep(action: "type", label: field.label)])
            reject(goal, type, [button, fresh])
            reject(goal, submit, [button])
            reject(goal, submit, [button, fresh])
            reject(goal, submit, [button, control(field.label, 2)])
            let other = name == "search" ? "find" : "search"
            reject(goal, submit, [control(other + " button"), control(other + " field", 2, focused: true)])
            #expect(try goal.decide(submit, controls: [button, field])?.intent == .click(button.label))
        }
    }

    @Test func repeatUsesSemanticTargetAndCapStillAllowsDone() throws {
        var goal = try #require(GlimmerGoal("Adjust the view", correction: false))
        let click = GoalReply(action: "click", id: 1)
        for name in ["show sidebar", "grid view", "zoom in", "expand", "show details"] {
            let proposed = try goal.decide(click, controls: [control(name + " button")])
            let accepted = try #require(proposed)
            goal.record(accepted)
            if goal.history.count == 1 {
                reject(goal, GoalReply(action: "click", id: 2), [control("back button"), control(name + " button", 2)])
            }
        }
        #expect(goal.history.count == 5)
        reject(goal, click, [control("next button")])
        #expect(try goal.decide(GoalReply(action: "done"), controls: []) == nil)
    }
}
