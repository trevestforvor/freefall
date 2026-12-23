import AppKit
import ApplicationServices
import Carbon
import FreefallCore

public enum ScopedIntent: Equatable, Sendable {
    case click(String)
    case type(String)

    public var visualQuery: String? {
        guard case .click(let name) = self, ScopedActionPolicy.valid(self) else { return nil }
        return ScopedActionPolicy.visualDescription(name)
    }
}

/// An opaque, single-use proposal. No pixels, field contents or element
/// handles are exposed to the caller or sent to a model.
public struct PreparedAction {
    public let label: String
    public let point: CGPoint
    fileprivate let ticket: UUID
    fileprivate let capture: HandsFreeGuideCapture
    fileprivate let frame: CapturedFrame
    fileprivate let session: ScopedAXSession
}

enum ScopedActionError: LocalizedError {
    case changed, blocked, unknown, selection, interrupted, uncertain
    var errorDescription: String? {
        switch self {
        case .changed: return "The window, control or focus changed. Ask again."
        case .blocked: return "This control or action isn’t supported safely. Use it yourself."
        case .unknown: return "I couldn’t identify one supported control. Try its exact label and role."
        case .selection: return "Place the caret in a plain editable field with no text selected."
        case .interrupted: return "Stopped because you took control or the approval ended."
        case .uncertain: return "The app didn’t confirm the action. Check it before trying again."
        }
    }
}

@MainActor public final class HandsFreeActionBackend {
    public var progress: ((Int) -> Void)?
    private var ticket: UUID?
    private var running = false

    public init() {}

    public static func supports(_ target: GuideTarget) -> Bool {
        target.allowed && ScopedActionPolicy.allowed(bundleID: target.bundleID)
    }

    public func prepare(_ intent: ScopedIntent, target: GuideTarget, capture: HandsFreeGuideCapture,
                        frame: CapturedFrame, hint: CGPoint?) async throws -> PreparedAction {
        guard !running else { throw ScopedActionError.interrupted }
        ticket = nil
        try Task.checkCancellation()
        guard Self.supports(target),
              ScopedActionPolicy.valid(intent) else { throw ScopedActionError.blocked }
        guard let window = capture.actionWindow(target, frame: frame) else { throw ScopedActionError.changed }
        let id = UUID()
        ticket = id
        let session = ScopedAXSession(target: target, window: window, intent: intent)
        let proposal = try await session.prepare(hint: hint)
        try Task.checkCancellation()
        guard ticket == id, capture.isCurrent(target, frame: frame) else { throw ScopedActionError.changed }
        var metadata = frame
        metadata.jpeg = Data()
        return PreparedAction(label: proposal.label, point: proposal.point, ticket: id,
                              capture: capture, frame: metadata, session: session)
    }

    public func perform(_ plan: PreparedAction, shouldContinue: @escaping @MainActor () -> Bool) async throws -> Int {
        guard !running, ticket == plan.ticket else { throw ScopedActionError.interrupted }
        ticket = nil
        running = true
        defer { running = false }
        let input = InputStamp()
        let check: @MainActor () -> Bool = {
            shouldContinue() && !Task.isCancelled && NSEvent.pressedMouseButtons == 0 &&
                NSEvent.modifierFlags.intersection([.command, .option, .control, .shift, .function]).isEmpty &&
                plan.capture.isCurrent(plan.session.target, frame: plan.frame) && input == InputStamp()
        }
        guard check() else { throw ScopedActionError.interrupted }
        var count = 0
        for piece in ScopedActionPolicy.parts(plan.session.intent) {
            if count > 0 { try await Task.sleep(for: .milliseconds(90)) }
            guard check() else { throw ScopedActionError.interrupted }
            try await plan.session.issue(piece, input: input, check: check)
            count += piece?.count ?? 1
            progress?(count)
        }
        return count
    }
}

/// Counts only. No event tap, keystrokes, mouse coordinates or clipboard.
private struct InputStamp: Equatable, Sendable {
    private static let events: [CGEventType] = [
        .keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown,
        .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .mouseMoved, .scrollWheel
    ]
    private let counts = events.map { CGEventSource.counterForEventType(.combinedSessionState, eventType: $0) }
}

enum ScopedActionPolicy {
    static let buttons: Set<String> = [
        "search", "find", "next", "previous", "back", "forward", "help", "more", "actions",
        "show sidebar", "hide sidebar", "sidebar", "library", "view", "show all", "home", "folders",
        "list view", "grid view", "icon view", "column view", "gallery view", "new tab", "sort",
        "sort by", "expand", "collapse", "refresh", "details", "show details", "hide details",
        "edit", "compose", "new document", "new note", "fonts", "format", "bold", "italic",
        "underline", "zoom in", "zoom out", "preview", "filter", "filters", "show filters"
    ]
    static func allowed(bundleID: String) -> Bool {
        !["com.apple.systempreferences", "com.apple.systemuiserver", "com.apple.controlcenter",
          "com.apple.terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.warp-stable",
          "com.apple.scripteditor2", "com.apple.automator", "com.apple.shortcuts",
          "com.apple.diskutility", "com.apple.activitymonitor"].contains(bundleID.lowercased())
    }

    static func valid(_ intent: ScopedIntent) -> Bool {
        switch intent {
        case .click(let name): return plain(name, limit: 80) && !sensitive(name)
        case .type(let text): return plain(text, limit: 256) && text.utf8.count <= 1024
        }
    }

    static func plain(_ text: String, limit: Int) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.count <= limit &&
        !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }
    }

    static func parts(_ intent: ScopedIntent) -> [String?] {
        guard case .type(let text) = intent else { return [nil] }
        var rest = text[...], pieces: [String?] = []
        while !rest.isEmpty {
            pieces.append(String(rest.prefix(6)))
            rest = rest.dropFirst(6)
        }
        return pieces
    }

    static func normalized(_ text: String) -> String {
        text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func sensitive(_ text: String) -> Bool {
        let compact = text.lowercased().filter(\.isLetter)
        return ["password", "passcode", "passphrase", "secret", "verificationcode", "securitycode",
                "pincode", "otpcode", "passkey", "authcode", "bankaccount", "seedphrase",
                "onetime", "creditcard", "cardnumber", "accountnumber", "credential", "authtoken",
                "apikey", "privatekey", "recoverykey", "recoveryphrase", "securityanswer", "cvv",
                "delete", "erase", "purchase", "transfer", "checkout", "send", "submit", "publish",
                "confirm", "allowaccess", "authorize", "signin", "login", "logout", "shutdown",
                "commandline", "terminal", "shellprompt"].contains(where: compact.contains) ||
            !Set(text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init))
                .isDisjoint(with: ["pin", "otp", "cvc", "ssn", "pay", "token", "sudo", "shell"])
    }

    struct Control: Equatable, Sendable {
        let name: String
        let button: Bool
        let bounds: CGRect
        var point: CGPoint { CGPoint(x: bounds.midX, y: bounds.midY) }
        var label: String {
            let suffix = button ? "button" : "field"
            if name.isEmpty { return "Text field" }
            return name.lowercased().hasSuffix(" " + suffix) ? name : name + " " + suffix
        }
    }

    static func visualDescription(_ text: String) -> String? {
        var q = normalized(text)
        if q.hasPrefix("the ") { q.removeFirst(4) }
        let colors: Set<String> = ["red", "blue", "green", "orange", "gray", "grey", "yellow",
                                   "purple", "black", "white"]
        if colors.contains(q) { return q + " button" }
        let descriptors = colors.union(["top", "bottom", "left", "right", "middle", "center", "first",
                                       "second", "third", "last", "upper", "lower", "large", "small"])
        let words = Set(q.split(separator: " ").map(String.init))
        let roles: Set<String> = ["button", "field", "box", "area"]
        guard !words.isDisjoint(with: descriptors), words.intersection(roles).count == 1,
              words.isSubset(of: descriptors.union(roles).union(["text", "on", "the", "in", "at", "of", "to"])) else {
            return nil
        }
        return q
    }

    static func resolve(_ query: String, in controls: [Control], hint: CGPoint?) -> Int? {
        var q = normalized(query)
        if q.hasPrefix("the ") { q.removeFirst(4) }
        if let hint {
            // A visual hint only narrows an explicit description. It never
            // grants permission for an arbitrary pixel or a different action.
            guard let visual = visualDescription(q) else { return nil }
            let words = Set(visual.split(separator: " ").map(String.init))
            let hits = controls.indices.filter { i in
                controls[i].bounds.contains(hint) &&
                    (controls[i].button ? words.contains("button") : !words.isDisjoint(with: ["field", "box", "area"]))
            }
            return hits.count == 1 ? hits[0] : nil
        }
        guard visualDescription(q) == nil else { return nil }
        let exact = controls.indices.filter { i in
            let c = controls[i]
            return normalized(c.label) == q || (c.button && normalized(c.name) == q)
        }
        if !exact.isEmpty { return exact.count == 1 ? exact[0] : nil }
        let matches = controls.indices.filter { normalized(controls[$0].name) == q }
        return matches.count == 1 ? matches[0] : nil
    }
}

private actor ScopedAXSession {
    typealias Control = ScopedActionPolicy.Control
    nonisolated let target: GuideTarget
    nonisolated let intent: ScopedIntent
    let window: GuideWindow

    private struct State {
        let app, window: AXNode
        let focus: AXNode?
    }
    private struct Bound {
        let node: AXNode
        let info: ElementSnapshot
        let subrole: String
        let control: Control
    }
    private var initial: State?
    private var selected: Bound?
    private var caret: Int?

    init(target: GuideTarget, window: GuideWindow, intent: ScopedIntent) {
        self.target = target
        self.window = window
        self.intent = intent
    }

    private func timed(_ node: AXNode) throws -> AXNode {
        guard node.pid == target.id,
              AXUIElementSetMessagingTimeout(node.element, 0.12) == .success else { throw ScopedActionError.changed }
        return node
    }

    private func attribute(_ node: AXNode, _ key: String) throws -> CFTypeRef? {
        var result: CFTypeRef?
        switch AXUIElementCopyAttributeValue(node.element, key as CFString, &result) {
        case .success: return result
        case .noValue, .attributeUnsupported: return nil
        default: throw ScopedActionError.changed
        }
    }

    private func same(_ a: AXNode?, _ b: AXNode?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return CFEqual(a.element, b.element)
    }

    private func current() throws -> State {
        guard AXPermission.trusted, !IsSecureEventInputEnabled(),
              ProcessIdentity.of(target.id) == target.identity else { throw ScopedActionError.blocked }
        let app = try timed(AXNode.application(pid: target.id))
        guard app.attr(kAXFrontmostAttribute) as? Bool == true,
              let focused = app.node(kAXFocusedWindowAttribute) else { throw ScopedActionError.changed }
        let w = try timed(focused)
        guard w.role == "AXWindow", w.subrole == "AXStandardWindow", w.frame == window.bounds,
              try attribute(w, kAXModalAttribute) as? Bool != true,
              try attribute(w, kAXMinimizedAttribute) as? Bool != true else { throw ScopedActionError.changed }
        if let n = try attribute(w, "AXWindowNumber") as? NSNumber, n.uint32Value != window.number {
            throw ScopedActionError.changed
        }
        guard !Executor.secureOrUnread(pid: target.id, lastSecure: false, read: {
            SecureFieldMask.focusedField(.app($0), Executor.focusAX)
        }) else { throw ScopedActionError.blocked }
        let focus = try app.focused.map(timed)
        if let initial, !same(initial.window, w) || !same(initial.focus, focus) { throw ScopedActionError.changed }
        return State(app: app, window: w, focus: focus)
    }

    // This reads presentation metadata only. In particular it never reads
    // AXValue, AXSelectedText or a rich text range from an editor.
    private func inspect(_ node: AXNode, in state: State) throws -> Bound? {
        let role = node.role
        let button = role == "AXButton"
        guard button || ["AXTextField", "AXSearchField", "AXTextArea"].contains(role),
              !Executor.mayBeSecure(node), node.attr(kAXEnabledAttribute) as? Bool == true,
              same(node.node(kAXWindowAttribute), state.window) else { return nil }
        let subrole = try attribute(node, kAXSubroleAttribute) as? String ?? ""
        guard button ? subrole.isEmpty : ["", "AXSearchField", "AXTextField", "AXTextArea"].contains(subrole),
              let info = ElementReader.snapshot(node), info.pid == target.id, info.role == role, info.enabled,
              !ScopedActionPolicy.sensitive(info.name), let rect = node.frame,
              let area = window.area else { return nil }
        let visible = rect.intersection(window.bounds).intersection(
            CGRect(x: area.x, y: area.y, width: area.widthPt, height: area.heightPt))
        guard !visible.isNull, visible.width >= 4, visible.height >= 4 else { return nil }
        let fields = info.name.components(separatedBy: "\u{1F}")
        guard fields.count == 4 else { return nil }
        let name = fields.prefix(3).first { !$0.isEmpty } ?? ""
        guard name.isEmpty || ScopedActionPolicy.plain(name, limit: 60) else { return nil }
        if button {
            guard ScopedActionPolicy.buttons.contains(ScopedActionPolicy.normalized(name)),
                  node.actions.contains(kAXPressAction) else { return nil }
        } else if case .click = intent {
            guard node.isSettable(kAXFocusedAttribute) else { return nil }
        }
        let control = Control(name: name, button: button, bounds: visible)
        return Bound(node: node, info: info, subrole: subrole, control: control)
    }

    private func validateContext(_ bound: Bound, _ state: State) throws {
        // A covered control or an element under a sheet, web page, menu or
        // transient dialog is not the visible native control that was approved.
        guard let hit = state.app.element(at: bound.control.point) else { throw ScopedActionError.changed }
        var cursor = try timed(hit)
        var seen = false
        for _ in 0..<24 {
            if same(cursor, state.window) {
                guard seen else { throw ScopedActionError.changed }
                return
            }
            let role = cursor.role
            let subrole = try attribute(cursor, kAXSubroleAttribute) as? String ?? ""
            guard !role.isEmpty, !ElementContext.isSecure(role: role, subrole: subrole),
                  ElementContext.layer(role: role, subrole: subrole) == nil,
                  !["AXWebArea", "AXMenuBar", "AXMenuItem", "AXLink", "AXBrowser", "AXApplication"].contains(role),
                  let parent = cursor.parent else { throw ScopedActionError.blocked }
            if same(cursor, bound.node) { seen = true }
            else if !seen && !["AXStaticText", "AXImage", "AXGroup"].contains(role) { throw ScopedActionError.changed }
            cursor = try timed(parent)
        }
        throw ScopedActionError.blocked
    }

    private func uncovered(_ point: CGPoint) -> Bool {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                   kCGNullWindowID) as? [[String: Any]] else { return false }
        let own = OwnWindows.snapshot()
        guard !own.takingClicks.contains(where: { $0.contains(point) }) else { return false }
        for row in rows {
            guard let box = row[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: box as CFDictionary), r.contains(point),
                  row[kCGWindowAlpha as String] as? Double != 0 else { continue }
            let owner = row[kCGWindowOwnerPID as String] as? pid_t
            guard let id = row[kCGWindowNumber as String] as? CGWindowID else { return false }
            if owner == getpid(), own.clickThrough.contains(Int(id)) { continue }
            // macOS may put a transparent, display-sized Dock surface above
            // all regular windows. Only disregard that exact OS surface when
            // the system-wide AX hit independently reaches the selected app.
            if let owner, let layer = row[kCGWindowLayer as String] as? Int,
               layer == Int(CGWindowLevelForKey(.dockWindow)),
               r == CGDisplayBounds(window.display.id),
               SecureFieldMask.processPath(owner) == "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock",
               AXNode.systemWide.element(at: point)?.pid == target.id { continue }
            return owner == target.id && id == window.number && r == window.bounds
        }
        return false
    }

    private func insertionPoint(_ bound: Bound, _ state: State) throws -> Int {
        let field = bound.node
        var selection = CFRange()
        guard !bound.control.button, same(field, state.focus), field.attr(kAXFocusedAttribute) as? Bool == true,
              field.isSettable(kAXSelectedTextAttribute),
              let value = field.attr(kAXSelectedTextRangeAttribute), CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(value as! AXValue, .cfRange, &selection),
              selection.location >= 0, selection.location < Int.max - 1024, selection.length == 0 else {
            throw ScopedActionError.selection
        }
        // Multi-selection editors can replace several ranges in one write.
        if let values = try attribute(field, "AXSelectedTextRanges") {
            var range = CFRange()
            guard let ranges = values as? [AXValue], ranges.count == 1,
                  AXValueGetValue(ranges[0], .cfRange, &range), range.location == selection.location,
                  range.length == 0 else { throw ScopedActionError.selection }
        }
        return selection.location
    }

    func prepare(hint: CGPoint?) throws -> Control {
        let state = try current()
        let bound: Bound
        switch intent {
        case .type:
            guard hint == nil, let focus = state.focus, let chosen = try inspect(focus, in: state) else {
                throw ScopedActionError.selection
            }
            bound = chosen
            caret = try insertionPoint(bound, state)
        case .click(let name):
            var stack = [state.window], candidates = [Bound]()
            let deadline = ContinuousClock.now + .seconds(2)
            var budget = 700
            while let item = stack.popLast() {
                try Task.checkCancellation()
                budget -= 1
                guard budget >= 0, ContinuousClock.now < deadline else { throw ScopedActionError.unknown }
                let node = try timed(item)
                let role = node.role
                let subrole = try attribute(node, kAXSubroleAttribute) as? String ?? ""
                guard !role.isEmpty else { throw ScopedActionError.changed }
                if ElementContext.isSecure(role: role, subrole: subrole) || role == "AXWebArea" { continue }
                if ElementContext.layer(role: role, subrole: subrole) != nil { throw ScopedActionError.blocked }
                if let control = try inspect(node, in: state) { candidates.append(control) }
                if AXNode.textRoles.contains(role) || ["AXButton", "AXStaticText", "AXImage"].contains(role) { continue }
                if let children = try attribute(node, kAXChildrenAttribute) as? [AXUIElement] {
                    guard children.count <= budget else { throw ScopedActionError.unknown }
                    stack += children.map(AXNode.init)
                }
            }
            guard let index = ScopedActionPolicy.resolve(name, in: candidates.map(\.control), hint: hint) else {
                throw ScopedActionError.unknown
            }
            bound = candidates[index]
        }
        try validateContext(bound, state)
        guard uncovered(bound.control.point) else { throw ScopedActionError.changed }
        initial = state
        selected = bound
        return bound.control
    }

    func issue(_ piece: String?, input: InputStamp, check: @MainActor () -> Bool) async throws {
        try Task.checkCancellation()
        let state = try current()
        guard let old = selected, let bound = try inspect(old.node, in: state),
              ElementCheck.changed(old.info, bound.info) == nil, old.subrole == bound.subrole,
              old.control == bound.control else { throw ScopedActionError.changed }
        try validateContext(bound, state)
        guard ProcessIdentity.of(target.id) == target.identity, uncovered(bound.control.point) else {
            throw ScopedActionError.changed
        }
        if piece != nil, try insertionPoint(bound, state) != caret { throw ScopedActionError.selection }
        guard await check(), input == InputStamp(), !IsSecureEventInputEnabled() else {
            throw ScopedActionError.interrupted
        }
        try Task.checkCancellation()
        // Exactly one mutation. A timeout or failed read-back is ambiguous,
        // so no repeat, replacement, simulated event or alternate path.
        let node = bound.node
        if let piece, let caret {
            guard node.set(kAXSelectedTextAttribute, piece as CFString),
                  (try? insertionPoint(bound, state)) == caret + piece.utf16.count else {
                throw ScopedActionError.uncertain
            }
            self.caret = caret + piece.utf16.count
        } else if piece == nil {
            let success = bound.control.button ? node.perform(kAXPressAction) :
                node.set(kAXFocusedAttribute, kCFBooleanTrue)
            guard success else { throw ScopedActionError.uncertain }
        } else { throw ScopedActionError.changed }
    }
}
