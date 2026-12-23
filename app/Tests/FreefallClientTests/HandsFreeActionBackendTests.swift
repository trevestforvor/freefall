import AppKit
import FreefallCore
import Testing
@testable import FreefallClient

@MainActor @Suite struct HandsFreeActionBackendTests {
    private typealias Policy = ScopedActionPolicy
    private let button = Policy.Control(name: "Search", button: true, bounds: CGRect(x: -200, y: 30, width: 80, height: 20))
    private let field = Policy.Control(name: "Search", button: false, bounds: CGRect(x: -400, y: 30, width: 180, height: 24))

    @Test func exactNamesRolesAndDuplicates() {
        let items = [field, button]
        #expect(Policy.resolve("Search", in: items, hint: nil) == 1)
        #expect(Policy.resolve("the search BUTTON", in: items, hint: nil) == 1)
        #expect(Policy.resolve("search field", in: items, hint: nil) == 0)
        #expect(Policy.resolve("search", in: [button, button], hint: nil) == nil)
        #expect(Policy.resolve("sea", in: items, hint: nil) == nil)
        #expect(field.label == "Search field" && button.label == "Search button")
        #expect(button.point == CGPoint(x: -160, y: 40))
    }

    @Test func visualHintCannotOverrideAnExplicitNameOrRole() {
        let items = [field, button]
        #expect(ScopedIntent.click("Blue").visualQuery == "blue button")
        #expect(ScopedIntent.click("the top left field").visualQuery == "top left field")
        #expect(ScopedIntent.click("Search").visualQuery == nil)
        #expect(ScopedIntent.type("blue button").visualQuery == nil)
        #expect(ScopedIntent.click("blue button field").visualQuery == nil)
        #expect(Policy.resolve("blue", in: items, hint: button.point) == 1)
        #expect(Policy.resolve("blue button", in: items, hint: button.point) == 1)
        #expect(Policy.resolve("the top left field", in: items, hint: field.point) == 0)
        #expect(Policy.resolve("top left button", in: items, hint: field.point) == nil)
        #expect(Policy.resolve("blue button", in: items, hint: CGPoint(x: 0, y: 0)) == nil)
        #expect(Policy.resolve("blue button", in: [button, button], hint: button.point) == nil)
        #expect(Policy.resolve("Delete", in: items, hint: button.point) == nil)
        #expect(Policy.resolve("click the first thing", in: items, hint: button.point) == nil)
    }

    @Test func irreversibleControlsAndSensitiveMetadataAreRefused() {
        for action in ["send", "send message", "delete", "save", "erase", "submit", "publish",
                       "archive", "buy", "pay", "confirm", "ok", "install", "restart", "close"] {
            #expect(!Policy.buttons.contains(action))
        }
        for name in ["New Tab", "Show Sidebar", "Search", "List View", "Format", "New Note"] {
            #expect(Policy.buttons.contains(Policy.normalized(name)))
        }
        for name in ["Passcode", "Secret key", "PIN", "Account Number", "one-time code", "send-button",
                     "confirm-send", "API Key", "shell prompt", "Verification code", "Password"] {
            #expect(Policy.sensitive(name))
        }
        #expect(!Policy.allowed(bundleID: "com.apple.Terminal"))
        #expect(!Policy.allowed(bundleID: "com.apple.systempreferences"))
        #expect(Policy.allowed(bundleID: "com.apple.TextEdit"))
        #expect(Policy.allowed(bundleID: "com.apple.finder"))
    }

    @Test func onlySingleLineTextAndWholeCharacters() {
        for text in ["", "   ", "a\tb", "a\rb", "\u{1B}", "ab\n", "a\u{2028}b", "x\u{202E}a",
                     String(repeating: "e", count: 257)] {
            #expect(!Policy.valid(.type(text)))
        }
        let text = "café e\u{301} 🙂 from Québec"
        #expect(Policy.valid(.type(text)))
        let parts = Policy.parts(.type(text)).compactMap { $0 }
        #expect(parts.count > 1)
        #expect(parts.allSatisfy { (1...6).contains($0.count) })
        #expect(parts.joined() == text)
        #expect(Policy.parts(.click("Search")) == [nil])
    }

    @Test func automaticRequestsAreAnExplicitSubsetOfReview() {
        #expect(Policy.automaticButtons.isSubset(of: Policy.buttons))
        for name in Policy.automaticButtons {
            #expect(HandsFreeActionBackend.supportsAutomatic(.click(name)))
            #expect(HandsFreeActionBackend.supportsAutomatic(.click(name + " button")))
        }
        for name in Policy.automaticFields {
            #expect(HandsFreeActionBackend.supportsAutomatic(.click(name)))
        }
        for name in ["send", "buy", "allow", "delete", "save", "compose", "edit", "new tab", "forward",
                     "first field", "blue", "red button", "on the left", "search field button", "next twice"] {
            #expect(!HandsFreeActionBackend.supportsAutomatic(.click(name)))
        }
        for text in ["blue sky", "Lunch and coffee at noon", "Café", String(repeating: "x", count: 120)] {
            #expect(HandsFreeActionBackend.supportsAutomatic(.type(text)))
        }
        for text in ["\n", "Hello\rWorld", "one\u{200B}two", "sudo", "password", "12 34",
                     "verification code", String(repeating: "x", count: 121)] {
            #expect(!HandsFreeActionBackend.supportsAutomatic(.type(text)))
        }
    }

    @Test func automaticChecksBothRequestedRoleAndActualControlMetadata() {
        #expect(Policy.automaticControl(field, metadata: "search-field", for: .click("Search field")))
        #expect(Policy.automaticControl(button, metadata: "search-button", for: .click("Search")))
        #expect(Policy.automaticControl(button, metadata: "search-button", for: .click("Search button")))
        #expect(Policy.automaticControl(field, metadata: "search-field", for: .type("blue sky")))
        #expect(!Policy.automaticControl(button, metadata: "Search", for: .type("blue sky")))
        #expect(!Policy.automaticControl(field, metadata: "Search", for: .click("Search")))
        #expect(!Policy.automaticControl(button, metadata: "Search", for: .click("Search field")))
        #expect(!Policy.automaticControl(button, metadata: "Search", for: .click("Next")))
        let unnamed = Policy.Control(name: "", button: false, bounds: field.bounds)
        #expect(!Policy.automaticControl(unnamed, metadata: "", for: .click("Text field")))
        #expect(Policy.automaticControl(unnamed, metadata: "", for: .type("blue sky")))
        for metadata in ["search\u{1F}confirm-send", "billingAddress", "password", "recipient",
                         "commandPalette", "permission", "run-command", "account number", "terminal"] {
            #expect(!Policy.automaticControl(field, metadata: metadata, for: .type("blue sky")))
            #expect(!Policy.automaticControl(button, metadata: metadata, for: .click("Search")))
        }
        for app in ["com.apple.Terminal", "io.alacritty", "com.apple.ScreenSharing", "org.wezfurlong.wezterm"] {
            #expect(!Policy.automaticApp(app))
        }
        #expect(Policy.automaticApp("ai.freefall.fixture"))
        #expect(Policy.automaticApp("com.apple.TextEdit"))
    }

    @Test func goalCatalogOnlyNamesUniqueSupportedControls() {
        let items = [field, button]
        #expect(Policy.goalLabel(at: 0, in: items, metadata: "search-field") == "search field")
        #expect(Policy.goalLabel(at: 1, in: items, metadata: "search-button") == "search button")
        #expect(Policy.goalLabel(at: 0, in: [field, field], metadata: "search-field") == nil)
        #expect(Policy.goalLabel(at: 0, in: [button, button], metadata: "search-button") == nil)
        #expect(Policy.goalLabel(at: 0, in: items, metadata: "password") == nil)
        #expect(Policy.goalLabel(at: 1, in: items, metadata: "confirm-send") == nil)
        for label in ["", "Send", "More", "Private notes about work", "Download"] {
            let control = Policy.Control(name: label, button: true, bounds: button.bounds)
            #expect(Policy.goalLabel(at: 0, in: [control], metadata: label) == nil)
        }
    }

    @Test func goalControlEncodingAndRoleAreRestricted() throws {
        func choice(_ name: String, focused: Bool = true, empty: Bool = true) -> GoalControl {
            GoalControl(id: 1, label: name, x: 34, y: 92, focused: focused, empty: empty)
        }
        let target = choice("search field")
        let encoded = try JSONEncoder().encode(target)
        let payload = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(Set(payload.keys) == ["id", "label", "x", "y", "focused", "empty"])
        #expect(payload["label"] as? String == "search field")
        #expect(target.permits(.click("Search field")))
        #expect(!target.permits(.click("Search button")))
        #expect(!target.permits(.click("Search")))
        #expect(target.permits(.type("blue sky")))
        #expect(!target.permits(.type("my password")))
        #expect(!choice("search field", focused: false).permits(.type("blue sky")))
        #expect(!choice("search field", empty: false).permits(.type("blue sky")))
        #expect(!choice("search button").permits(.type("blue sky")))
        #expect(!choice("send button").permits(.click("send button")))
    }

    @Test func syntheticGoalChoiceCannotAuthorizeAnAction() async throws {
        let target = GuideTarget(identity: ProcessIdentity(pid: 73, startSec: 100, startUsec: 2),
                                 name: "Fixture", bundleID: "example.fixture")
        let display = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 800, heightPt: 600, scale: 2)
        let window = GuideWindow(number: 12, bounds: CGRect(x: 70, y: 40, width: 330, height: 220), display: display)
        let ctx = try #require(CGContext(data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 128,
                                        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        ctx.setFillColor(gray: 0.8, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 128))
        let image = try #require(ctx.makeImage())
        let frame = CapturedFrame(jpeg: try #require(ScreenCapturer.jpeg(image, quality: 0.8)), seq: 1, ts: 1,
                                  width: 128, height: 128, display: try #require(window.area), changedRect: nil,
                                  cropped: true, windows: 1, captured: 0.8)
        let capture = HandsFreeGuideCapture(window: { _ in window }, read: { _, _ in frame })
        let active = try await capture.capture(target)
        let backend = HandsFreeActionBackend()
        let fake = GoalControl(id: 1, label: "search field", x: 64, y: 64, focused: true, empty: true)
        for intent in [ScopedIntent.click("search field"), .type("blue sky")] {
            await #expect(throws: ScopedActionError.self) {
                _ = try await backend.prepare(intent, target: target, capture: capture, frame: active,
                                              hint: nil, automatic: true, goalControl: fake)
            }
        }
        capture.cancel()
        await #expect(throws: ScopedActionError.self) {
            _ = try await backend.goalControls(target: target, capture: capture, frame: active)
        }
    }

    @Test func staleOrWrongProcessCannotReachAccessibility() async throws {
        let target = GuideTarget(identity: ProcessIdentity(pid: 73, startSec: 100, startUsec: 2),
                                 name: "Fixture", bundleID: "example.fixture")
        let display = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 800, heightPt: 600, scale: 2)
        let window = GuideWindow(number: 12, bounds: CGRect(x: 70, y: 40, width: 330, height: 220), display: display)
        let capture = HandsFreeGuideCapture(window: { $0 == target ? window : nil }, read: { _, _ in
            Issue.record("No picture should be requested")
            throw ScopedActionError.changed
        })
        let frame = CapturedFrame(jpeg: Data(), seq: 0, ts: 0, width: 32, height: 32, display: display, changedRect: nil)
        let backend = HandsFreeActionBackend()
        #expect(capture.currentWindowID(target) == 12)
        let restarted = GuideTarget(identity: ProcessIdentity(pid: 73, startSec: 101, startUsec: 2),
                                    name: target.name, bundleID: target.bundleID)
        #expect(capture.currentWindowID(restarted) == nil)
        for intent in [ScopedIntent.click("Search"), .type("demo"), .click("Send"), .type("\n")] {
            await #expect(throws: ScopedActionError.self) {
                _ = try await backend.prepare(intent, target: target, capture: capture, frame: frame, hint: nil)
            }
        }
    }
}
