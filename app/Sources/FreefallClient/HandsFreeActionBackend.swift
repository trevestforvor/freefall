import AppKit
import ApplicationServices
import Carbon
import FreefallCore

public enum WebScrollDirection: String, Sendable, CaseIterable {
    case up, down
    public var label: String { "scroll " + rawValue }

    public init?(label: String) {
        guard let direction = Self.allCases.first(where: { $0.label == label }) else { return nil }
        self = direction
    }

    // Choose one nearby accessibility element, never a global wheel event.
    // Skip distant, oversized, horizontal or already visible anchors.
    func distance(to rect: CGRect, in viewport: CGRect) -> CGFloat? {
        guard !viewport.isEmpty, rect.size.width >= 4, rect.size.height >= 0,
              rect.height <= viewport.height, rect.minX >= viewport.minX, rect.maxX <= viewport.maxX
        else { return nil }
        // Chromium clips an offscreen element to a zero-height strip on
        // the viewport boundary. It may be revealed but never clicked there.
        if rect.height == 0 {
            guard rect.minY == (self == .down ? viewport.maxY : viewport.minY) else { return nil }
            return viewport.height
        }
        let beyond = self == .down ? rect.maxY - viewport.maxY : viewport.minY - rect.minY
        guard beyond > 0, beyond <= viewport.height * 1.1 else { return nil }
        return abs(beyond - viewport.height * 0.72)
    }

    func acknowledged(from before: CGRect, to after: CGRect, in viewport: CGRect) -> Bool {
        guard distance(to: before, in: viewport) != nil,
              after.size.height > 0, viewport.contains(after),
              before.width == after.width, before.minX == after.minX else { return false }
        if before.height == 0 {
            // The same AX node must acquire real bounds inside the page.
            return self == .down ? after.minY < before.minY : after.maxY > before.maxY
        }
        guard before.height == after.height else { return false }
        return self == .down ? after.minY < before.minY : after.minY > before.minY
    }
}

public enum ScopedIntent: Equatable, Sendable {
    case click(String)
    case type(String)
    case scroll(WebScrollDirection)

    public var isWebNavigation: Bool {
        switch self {
        case .scroll: return true
        case .click(let name): return ScopedActionPolicy.normalized(name).hasPrefix("link: ")
        case .type: return false
        }
    }

    public var visualQuery: String? {
        guard case .click(let name) = self, ScopedActionPolicy.valid(self) else { return nil }
        return ScopedActionPolicy.visualDescription(name)
    }
}

/// Frame-local choices only. A model sees canonical names and screenshot
/// points. The issuing backend requires the original, unencoded binding.
public struct GoalControl: Encodable, Sendable {
    public let id: Int
    public let label: String
    public let x, y: Int
    public let focused, empty: Bool
    // A destination stays on the Mac. It cannot be supplied by the planner.
    var destination: URL? = nil
    fileprivate var binding: GoalBinding? = nil
    private enum CodingKeys: String, CodingKey { case id, label, x, y, focused, empty }

    init(id: Int, label: String, x: Int, y: Int, focused: Bool, empty: Bool) {
        self.id = id
        self.label = label
        self.x = x
        self.y = y
        self.focused = focused
        self.empty = empty
    }

    func permits(_ intent: ScopedIntent) -> Bool {
        guard ScopedActionPolicy.automatic(intent) else { return false }
        switch intent {
        case .scroll(let direction): return direction.label == label && !focused && !empty
        case .click(let name):
            return ScopedActionPolicy.normalized(name) == label &&
                (!intent.isWebNavigation || (destination != nil && destination == binding?.control.link))
        case .type: return focused && empty && ScopedActionPolicy.automaticFields.contains(label)
        }
    }
}

/// These AX identities are immutable and used solely for CFEqual on the
/// executor actor. All AX reads and mutations use freshly resolved controls.
private struct GoalBinding: @unchecked Sendable {
    let batch: UUID
    let page: WebGoalPage?
    let window: AXUIElement
    let focus: AXUIElement?
    let element: AXUIElement
    let info: ElementSnapshot
    let subrole: String
    let control: ScopedActionPolicy.Control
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
    case changed, blocked, unknown, selection, interrupted, uncertain, notEmpty
    var errorDescription: String? {
        switch self {
        case .changed: return "The window, control or focus changed. Ask again."
        case .blocked: return "This control or action isn’t supported safely. Use it yourself."
        case .unknown: return "I couldn’t identify one supported control. Try its exact label and role."
        case .selection: return "Place the caret in a plain editable field with no text selected."
        case .interrupted: return "Stopped because you took control or the approval ended."
        case .notEmpty: return "Place the cursor in an empty field before starting these steps."
        case .uncertain: return "The app didn’t confirm the action. Check it before trying again."
        }
    }
}

@MainActor public final class HandsFreeActionBackend {
    /// Accessibility can acknowledge focus before ScreenCaptureKit publishes
    /// the new window state. Wait before the next capture, never retry input.
    public static let settleTime: Duration = .milliseconds(220)

    public var progress: ((Int) -> Void)?
    private var ticket: UUID?
    private var lastCompleted: UUID?
    private var catalog: (batch: UUID, source: ObjectIdentifier, target: GuideTarget, window: GuideWindow,
                          seq: UInt32, mapping: Mapping)?
    private var running = false

    public init() {}

    public static func supports(_ target: GuideTarget) -> Bool {
        target.allowed && ScopedActionPolicy.allowed(bundleID: target.bundleID)
    }

    public static func supportsAutomaticTarget(_ target: GuideTarget) -> Bool {
        supports(target) && ScopedActionPolicy.automaticApp(target.bundleID)
    }

    nonisolated public static func supportsAutomatic(_ intent: ScopedIntent) -> Bool {
        ScopedActionPolicy.automatic(intent)
    }

    /// Discovery retires old choices, but leaves the preceding successful
    /// action available to the focus/caret continuity check in prepare().
    public func goalControls(target: GuideTarget, capture: HandsFreeGuideCapture,
                             frame: CapturedFrame, page: WebGoalPage? = nil) async throws -> [GoalControl] {
        guard !running else { throw ScopedActionError.interrupted }
        ticket = nil
        catalog = nil
        try Task.checkCancellation()
        guard Self.supportsAutomaticTarget(target), target.usesWebGoals == (page != nil),
              page == nil || page?.target == target else { throw ScopedActionError.blocked }
        guard frame.cropped, frame.windows == 1, let window = capture.actionWindow(target, frame: frame)
        else { throw ScopedActionError.changed }
        let batch = UUID()
        catalog = (batch, ObjectIdentifier(capture), target, window, frame.seq, frame.mapping)
        // A read-only session has no executable intent or ticket.
        let session = ScopedAXSession(target: target, window: window, intent: .click(""),
                                      automatic: true, requireEmpty: false, page: page)
        let choices = try await session.discover(mapping: frame.mapping, batch: batch)
        try Task.checkCancellation()
        guard catalog?.batch == batch, capture.isCurrent(target, frame: frame) else { throw ScopedActionError.changed }
        return choices
    }

    public func prepare(_ intent: ScopedIntent, target: GuideTarget, capture: HandsFreeGuideCapture,
                        frame: CapturedFrame, hint: CGPoint?, automatic: Bool = false,
                        after: PreparedAction? = nil, requireEmpty: Bool = false,
                        goalControl: GoalControl? = nil) async throws -> PreparedAction {
        guard !running else { throw ScopedActionError.interrupted }
        let discovery = catalog
        catalog = nil
        ticket = nil
        let completed = lastCompleted
        lastCompleted = nil
        try Task.checkCancellation()
        guard !intent.isWebNavigation || (automatic && target.usesWebGoals && goalControl?.binding?.page != nil),
              Self.supports(target),
              ScopedActionPolicy.valid(intent) else { throw ScopedActionError.blocked }
        guard let window = capture.actionWindow(target, frame: frame) else { throw ScopedActionError.changed }
        if let goalControl {
            guard automatic, hint == nil, goalControl.permits(intent) else { throw ScopedActionError.blocked }
            guard let discovery, discovery.batch == goalControl.binding?.batch,
                  discovery.source == ObjectIdentifier(capture), discovery.target == target,
                  discovery.window == window, frame.cropped, frame.windows == 1,
                  discovery.seq == frame.seq, discovery.mapping == frame.mapping else {
                throw ScopedActionError.changed
            }
        }
        if automatic {
            guard hint == nil, Self.supportsAutomatic(intent),
                  ScopedActionPolicy.automaticApp(target.bundleID) else { throw ScopedActionError.blocked }
            if let after {
                guard after.ticket == completed, after.capture === capture,
                      after.session.target == target, after.session.window == window else {
                    throw ScopedActionError.changed
                }
            }
        } else if after != nil || requireEmpty {
            throw ScopedActionError.blocked
        }
        let id = UUID()
        ticket = id
        let session = ScopedAXSession(target: target, window: window, intent: intent,
                                      automatic: automatic, requireEmpty: requireEmpty || goalControl != nil,
                                      page: goalControl?.binding?.page)
        let proposal = try await session.prepare(hint: hint, after: after?.session, goal: goalControl)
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
        for piece in ScopedActionPolicy.parts(plan.session.intent, webField: plan.session.webField) {
            if count > 0 { try await Task.sleep(for: .milliseconds(90)) }
            guard check() else { throw ScopedActionError.interrupted }
            try await plan.session.issue(piece, input: input, check: check)
            count += piece?.count ?? 1
            progress?(count)
        }
        if plan.session.automatic { lastCompleted = plan.ticket }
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

    // Automatic actions are a strict subset of reviewed actions. Require an
    // exact spoken role for fields and never infer a target from model pixels.
    static let automaticButtons: Set<String> = [
        "search", "find", "next", "previous", "back", "show sidebar", "hide sidebar",
        "show details", "hide details", "expand", "collapse", "zoom in", "zoom out",
        "list view", "grid view", "icon view", "column view", "gallery view"
    ]
    static let automaticFields: Set<String> = [
        "search field", "find field", "filter field", "title field", "notes field",
        "description field", "text field", "body field"
    ]

    static func automaticApp(_ bundleID: String) -> Bool {
        let key = bundleID.lowercased()
        return allowed(bundleID: key) &&
            !["terminal", "iterm", "ghostty", "alacritty", "tmux", "wezterm", "hyperterm", "kitty",
              "dev.warp.", "console", "remote-desktop", "remotedesktop", "teamviewer",
              "anydesk", "screensharing", "vncviewer"].contains(where: key.contains)
    }

    static func automatic(_ intent: ScopedIntent) -> Bool {
        guard valid(intent) else { return false }
        switch intent {
        case .click(let name):
            if intent.isWebNavigation { return name == WebGoalPolicy.linkName(String(name.dropFirst(6))) }
            let q = normalized(name)
            if automaticFields.contains(q) { return true }
            let button = q.hasSuffix(" button") ? String(q.dropLast(7)) : q
            return automaticButtons.contains(button)
        case .scroll: return true
        case .type(let text):
            return text.count <= 120 && !sensitive(text) && text.filter(\.isNumber).count < 4 &&
                !text.unicodeScalars.contains { $0.properties.isDefaultIgnorableCodePoint }
        }
    }

    static func automaticControl(_ control: Control, metadata: String, for intent: ScopedIntent) -> Bool {
        guard automatic(intent), !sensitive(metadata) else { return false }
        let compact = metadata.lowercased().filter(\.isLetter)
        guard !["checkout", "billing", "payment", "routingnumber", "securitycode", "authentication",
                "unlock", "recipient", "passphrase", "apiaccess", "password", "cardholder",
                "addressbar", "omnibox", "commandpalette", "commandprompt", "shell", "runcommand",
                "executecode", "scripteditor", "install", "purchase", "permission", "approval",
                "delete", "discard", "authorize", "subscribe", "upload", "archive", "forwardmessage"]
                .contains(where: compact.contains) else { return false }
        switch intent {
        case .scroll(let direction): return control.scroll == direction && control.link == nil && control.name == direction.label
        case .type: return !control.button && control.link == nil && control.scroll == nil
        case .click(let query):
            guard control.scroll == nil else { return false }
            if control.link != nil { return intent.isWebNavigation && query == control.name && control.button }
            let q = normalized(query)
            if control.button {
                let name = normalized(control.name)
                return automaticButtons.contains(name) && (q == name || q == name + " button")
            }
            return !control.name.isEmpty && automaticFields.contains(q) && normalized(control.label) == q
        }
    }

    static func valid(_ intent: ScopedIntent) -> Bool {
        switch intent {
        case .scroll: return true
        case .click(let name): return plain(name, limit: 80) && !sensitive(name)
        case .type(let text): return plain(text, limit: 256) && text.utf8.count <= 1024
        }
    }

    static func plain(_ text: String, limit: Int) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.count <= limit &&
        !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }
    }

    static func parts(_ intent: ScopedIntent, webField: Bool = false) -> [String?] {
        guard case .type(let text) = intent else { return [nil] }
        // A web field receives one complete value, never several replacements.
        if webField { return [text] }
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
        var link: URL? = nil
        var scroll: WebScrollDirection? = nil
        var point: CGPoint { CGPoint(x: bounds.midX, y: bounds.midY) }
        var label: String {
            if link != nil || scroll != nil { return name }
            let suffix = button ? "button" : "field"
            if name.isEmpty { return "Text field" }
            return name.lowercased().hasSuffix(" " + suffix) ? name : name + " " + suffix
        }
    }

    /// Screen labels are derived exclusively from the automatic vocabulary.
    /// A duplicate in the native tree is ambiguous even if one copy is covered.
    static func goalLabel(at index: Int, in items: [Control], metadata: String) -> String? {
        guard items.indices.contains(index) else { return nil }
        let control = items[index]
        let label = normalized(control.label)
        let intent = control.scroll.map(ScopedIntent.scroll) ?? .click(label)
        guard automaticControl(control, metadata: metadata, for: intent),
              resolve(label, in: items, hint: nil) == index else { return nil }
        return label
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
    nonisolated let window: GuideWindow
    nonisolated let automatic: Bool
    private let requireEmpty: Bool
    private let page: WebGoalPage?
    nonisolated var webField: Bool { page != nil }
    private var insertionAttribute: String { webField ? kAXValueAttribute : kAXSelectedTextAttribute }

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

    init(target: GuideTarget, window: GuideWindow, intent: ScopedIntent, automatic: Bool, requireEmpty: Bool, page: WebGoalPage?) {
        self.target = target
        self.window = window
        self.intent = intent
        self.automatic = automatic
        self.requireEmpty = requireEmpty
        self.page = page
    }

    // Retain an immutable AX identity only for CFEqual. All live AX calls use
    // the receiving session's freshly read element, never this earlier handle.
    private struct FieldIdentity: @unchecked Sendable {
        private let element: AXUIElement
        let snapshot: ElementSnapshot
        let caret: Int?
        let counted: Bool

        init(_ field: Bound, caret: Int?, counted: Bool) {
            element = field.node.element
            snapshot = field.info
            self.caret = caret
            self.counted = counted
        }

        func matches(_ field: Bound) -> Bool {
            CFEqual(element, field.node.element) && snapshot == field.info
        }
    }
    private var priorField: FieldIdentity?

    private func completedField() -> FieldIdentity? {
        guard let selected, !selected.control.button else { return nil }
        return FieldIdentity(selected, caret: caret, counted: requireEmpty)
    }

    private func verifyPriorField(_ state: State) throws {
        guard let priorField else { return }
        guard let focus = state.focus, let field = try inspect(focus, in: state), priorField.matches(field) else {
            throw ScopedActionError.changed
        }
        if let end = priorField.caret {
            guard try insertionPoint(field, state) == end else { throw ScopedActionError.selection }
            if priorField.counted { try verifyLength(field, end) }
        }
    }

    private func verifyLength(_ field: Bound, _ expected: Int) throws {
        // No AXValue, range text or clipboard reads, including on failure.
        guard let length = try attribute(field.node, kAXNumberOfCharactersAttribute) as? NSNumber,
              CFGetTypeID(length) == CFNumberGetTypeID(), length.intValue == expected else {
            throw expected == 0 ? ScopedActionError.notEmpty : ScopedActionError.changed
        }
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
        if let page {
            guard page.target == target, CFEqual(page.window, w.element) else { throw WebGoalError.changed }
            try page.verify()
        }
        guard !Executor.secureOrUnread(pid: target.id, lastSecure: false, read: {
            SecureFieldMask.focusedField(.app($0), Executor.focusAX)
        }, pageClean: { id in
            guard let page, id == SecureFieldMask.identity(page.root) else { return false }
            return SecureFieldMask.checkRememberedPage(id) == .clean
        }) else { throw ScopedActionError.blocked }
        var focus = try app.focused.map(timed)
        // Some renderers report the document at application level and the
        // focused field one level below. Accept only an explicit focused node.
        if let page, let root = focus, CFEqual(root.element, page.root),
           let child = root.node(kAXFocusedUIElementAttribute), child.attr(kAXFocusedAttribute) as? Bool == true {
            focus = try timed(child)
        }
        if let initial, !same(initial.window, w) || !same(initial.focus, focus) { throw ScopedActionError.changed }
        return State(app: app, window: w, focus: focus)
    }

    // This reads presentation metadata only. In particular it never reads
    // AXValue, AXSelectedText or a rich text range from an editor.
    private func inspect(_ node: AXNode, in state: State) throws -> Bound? {
        let role = node.role
        let link = page != nil && role == "AXLink"
        let button = role == "AXButton" || link
        guard button || ["AXTextField", "AXSearchField", "AXTextArea"].contains(role) ||
                (page != nil && role == "AXComboBox"),
              !Executor.mayBeSecure(node), node.attr(kAXEnabledAttribute) as? Bool == true,
              same(node.node(kAXWindowAttribute), state.window) else { return nil }
        let subrole = try attribute(node, kAXSubroleAttribute) as? String ?? ""
        guard button ? subrole.isEmpty : ["", "AXSearchField", "AXTextField", "AXTextArea"].contains(subrole),
              var info = ElementReader.snapshot(node), info.pid == target.id, info.role == role, info.enabled,
              !ScopedActionPolicy.sensitive(info.name), let rect = node.frame,
              let area = window.area else { return nil }
        let visible = rect.intersection(window.bounds).intersection(
            CGRect(x: area.x, y: area.y, width: area.widthPt, height: area.heightPt))
        guard !visible.isNull, visible.width >= 4, visible.height >= 4 else { return nil }
        let fields = info.name.components(separatedBy: "\u{1F}")
        guard fields.count == 4 else { return nil }
        var name = fields.prefix(3).first { !$0.isEmpty } ?? ""
        guard name.isEmpty || ScopedActionPolicy.plain(name, limit: 60) else { return nil }
        if let page {
            // Bind DOM identity locally. Never share arbitrary labels, values
            // or identifiers from the page with the planner as trusted names.
            let dom = try attribute(node, "AXDOMIdentifier") as? String ?? ""
            info.name += "\u{1F}" + dom
            guard page.viewport.contains(visible), rect == visible else { return nil }
            if link {
                guard let url = try attribute(node, kAXURLAttribute) as? URL, page.permitsLink(url),
                      node.actions.contains(kAXPressAction) else { return nil }
                if name.isEmpty {
                    let children = node.children
                    guard children.count == 1, let text = children.first, text.role == "AXStaticText",
                          text.pid == target.id else { return nil }
                    name = text.string(kAXValueAttribute) ?? ""
                }
                guard let label = WebGoalPolicy.linkName(name) else { return nil }
                return Bound(node: node, info: info, subrole: subrole,
                             control: Control(name: label, button: true, bounds: visible, link: url))
            }
            guard try attribute(node, kAXURLAttribute) == nil,
                  let canonical = WebGoalPolicy.name(name, role: role, subrole: subrole, metadata: info.name),
                  button || node.isSettable(insertionAttribute)
            else { return nil }
            name = canonical
        }
        if button {
            guard ScopedActionPolicy.buttons.contains(ScopedActionPolicy.normalized(name)),
                  node.actions.contains(kAXPressAction) else { return nil }
        } else if case .click = intent {
            guard node.isSettable(kAXFocusedAttribute) else { return nil }
        }
        let control = Control(name: name, button: button, bounds: visible)
        return Bound(node: node, info: info, subrole: subrole, control: control)
    }

    private func validateContext(_ bound: Bound, _ state: State, for candidate: ScopedIntent? = nil) throws {
        if automatic && !ScopedActionPolicy.automaticControl(bound.control, metadata: bound.info.name, for: candidate ?? intent) {
            throw ScopedActionError.blocked
        }
        // A covered control or an element under a sheet, web page, menu or
        // transient dialog is not the visible native control that was approved.
        guard let hit = state.app.element(at: bound.control.point) else { throw ScopedActionError.changed }
        if bound.control.scroll != nil {
            guard let page else { throw ScopedActionError.blocked }
            // The anchor is offscreen. Validate its ancestry independently
            // from the visible preview point, which must hit the same page.
            try verifyDocument(hit, page)
            try verifyDocument(bound.node, page)
            return
        }
        var cursor = try timed(hit)
        var seen = false
        var seenPage = false
        for _ in 0..<(page == nil ? 24 : 48) {
            if same(cursor, state.window) {
                guard seen, seenPage == (page != nil) else { throw ScopedActionError.changed }
                return
            }
            let role = cursor.role
            let subrole = try attribute(cursor, kAXSubroleAttribute) as? String ?? ""
            guard !role.isEmpty, !ElementContext.isSecure(role: role, subrole: subrole),
                  ElementContext.layer(role: role, subrole: subrole) == nil,
                  !["AXMenuBar", "AXMenuItem", "AXBrowser", "AXApplication"].contains(role),
                  role != "AXLink" || (page != nil && bound.control.link != nil && same(cursor, bound.node)),
                  let parent = cursor.parent else { throw ScopedActionError.blocked }
            if role == "AXWebArea" {
                guard let page, seen, !seenPage, CFEqual(page.root, cursor.element) else {
                    throw ScopedActionError.blocked
                }
                seenPage = true
            } else if page != nil && ["AXToolbar", "AXSheet", "AXTabGroup"].contains(role) {
                throw ScopedActionError.blocked
            }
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
              field.isSettable(insertionAttribute),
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

    private func verifyDocument(_ node: AXNode, _ page: WebGoalPage) throws {
        var cursor = try timed(node)
        for _ in 0..<48 {
            if CFEqual(page.root, cursor.element) { return }
            let role = cursor.role, subrole = cursor.subrole
            guard !role.isEmpty, !ElementContext.isSecure(role: role, subrole: subrole),
                  ElementContext.layer(role: role, subrole: subrole) == nil,
                  !["AXWebArea", "AXScrollArea", "AXIframe", "AXMenu", "AXToolbar", "AXSheet"].contains(role),
                  let parent = cursor.parent else { throw ScopedActionError.blocked }
            cursor = try timed(parent)
        }
        throw ScopedActionError.blocked
    }

    private func controls(in state: State) throws -> [Bound] {
        var stack = page.map { [AXNode($0.root)] } ?? [state.window], candidates = [Bound]()
        let deadline = ContinuousClock.now + .seconds(2)
        var anchors: [WebScrollDirection: (distance: CGFloat, bound: Bound)] = [:]
        var budget = 700
        while let item = stack.popLast() {
            try Task.checkCancellation()
            budget -= 1
            guard budget >= 0, ContinuousClock.now < deadline else { throw ScopedActionError.unknown }
            let node = try timed(item)
            let role = node.role
            let subrole = try attribute(node, kAXSubroleAttribute) as? String ?? ""
            guard !role.isEmpty else { throw ScopedActionError.changed }
            if let page {
                // Never recurse into another document, even a same-origin iframe.
                guard (role != "AXWebArea" || CFEqual(node.element, page.root)),
                      !ElementContext.isSecure(role: role, subrole: subrole),
                      !["AXIframe", "AXSheet", "AXDialog", "AXMenu"].contains(role) else {
                    throw WebGoalError.unsafe
                }
                if ["AXLink", "AXHeading", "AXStaticText", "AXImage", "AXButton"].contains(role),
                   let rect = node.frame {
                    for direction in WebScrollDirection.allCases {
                        guard let distance = direction.distance(to: rect, in: page.viewport),
                              // Depth-first traversal visits siblings in reverse.
                              // For clipped ties prefer the nearest in document order.
                              distance < (anchors[direction]?.distance ?? .infinity) ||
                                  (rect.height == 0 && direction == .down && distance == anchors[direction]?.distance),
                              same(node.node(kAXWindowAttribute), state.window),
                              node.actions.contains("AXScrollToVisible") else { continue }
                        let info = ElementSnapshot(role: role, name: direction.label,
                            frame: [rect.minX, rect.minY, rect.width, rect.height], enabled: true, pid: target.id)
                        let viewport = page.viewport
                        let bounds = CGRect(x: viewport.midX - 2,
                            y: viewport.minY + viewport.height * (direction == .down ? 0.8 : 0.2) - 2,
                            width: 4, height: 4)
                        let control = Control(name: direction.label, button: true, bounds: bounds, scroll: direction)
                        anchors[direction] = (distance, Bound(node: node, info: info, subrole: subrole, control: control))
                    }
                }
            } else if ElementContext.isSecure(role: role, subrole: subrole) || role == "AXWebArea" { continue }
            if ElementContext.layer(role: role, subrole: subrole) != nil { throw ScopedActionError.blocked }
            if let control = try inspect(node, in: state) { candidates.append(control) }
            if AXNode.textRoles.contains(role) || ["AXButton", "AXLink", "AXStaticText", "AXImage"].contains(role) { continue }
            if let children = try attribute(node, kAXChildrenAttribute) as? [AXUIElement] {
                guard children.count <= budget else { throw ScopedActionError.unknown }
                stack += children.map(AXNode.init)
            }
        }
        guard page != nil else { return candidates }
        return WebScrollDirection.allCases.compactMap { anchors[$0]?.bound } +
            candidates.filter { $0.control.link == nil } + candidates.filter { $0.control.link != nil }
    }

    private func emptyField(_ bound: Bound) -> Bool {
        guard !bound.control.button else { return false }
        do { try verifyLength(bound, 0); return true }
        catch { return false }
    }

    func discover(mapping: Mapping, batch: UUID) async throws -> [GoalControl] {
        let state = try current()
        initial = state
        let candidates = try controls(in: state)
        let items = candidates.map(\.control)
        var result: [GoalControl] = []
        let deadline = ContinuousClock.now + .seconds(2)
        for (index, bound) in candidates.enumerated() {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw ScopedActionError.unknown }
            let point = bound.control.point
            guard let label = ScopedActionPolicy.goalLabel(at: index, in: items, metadata: bound.info.name),
                  let pixel = mapping.toShot(point.x, point.y) else { continue }
            // Immediately after a scroll, Chromium can initially report the
            // enclosing group at the link center. Give its hit test one turn
            // to settle, then require the normal identity and visibility checks.
            if bound.control.link != nil, state.app.element(at: point)?.role == "AXGroup" {
                try await Task.sleep(for: .milliseconds(35))
            }
            guard (try? validateContext(bound, state, for: bound.control.scroll.map(ScopedIntent.scroll) ?? .click(label))) != nil,
                  uncovered(point) else { continue }
            let focused = bound.control.link == nil && bound.control.scroll == nil && same(state.focus, bound.node)
            if focused && result.contains(where: { $0.focused }) { throw ScopedActionError.changed }
            var choice = GoalControl(id: result.count + 1, label: label, x: pixel.x, y: pixel.y,
                                     focused: focused, empty: emptyField(bound))
            choice.destination = bound.control.link
            choice.binding = GoalBinding(batch: batch, page: page, window: state.window.element, focus: state.focus?.element,
                                         element: bound.node.element, info: bound.info,
                                         subrole: bound.subrole, control: bound.control)
            result.append(choice)
            if result.count == 24 { break }
        }
        _ = try current()
        return result
    }

    private func verifyGoal(_ goal: GoalControl, _ bound: Bound, _ state: State) throws {
        guard let old = goal.binding, CFEqual(old.window, state.window.element),
              same(old.focus.map(AXNode.init), state.focus), CFEqual(old.element, bound.node.element),
              old.info == bound.info, old.subrole == bound.subrole, old.control == bound.control,
              goal.destination == bound.control.link,
              goal.focused == (bound.control.link == nil && bound.control.scroll == nil && same(state.focus, bound.node)),
              goal.empty == emptyField(bound) else {
            throw ScopedActionError.changed
        }
    }

    func prepare(hint: CGPoint?, after: ScopedAXSession?, goal: GoalControl?) async throws -> Control {
        if let after {
            priorField = await after.completedField()
            // A button that happens to move focus is not a field selection.
            if case .type = intent, priorField == nil { throw ScopedActionError.selection }
        }
        try Task.checkCancellation()
        let state = try current()
        try verifyPriorField(state)
        let bound: Bound
        switch intent {
        case .type:
            guard hint == nil, let focus = state.focus, let chosen = try inspect(focus, in: state) else {
                throw ScopedActionError.selection
            }
            bound = chosen
            caret = try insertionPoint(bound, state)
            if requireEmpty {
                guard caret == 0 else { throw ScopedActionError.notEmpty }
                try verifyLength(bound, 0)
            }
        case .scroll(let direction):
            guard page != nil, goal != nil,
                  let chosen = try controls(in: state).first(where: { $0.control.scroll == direction })
            else { throw ScopedActionError.changed }
            bound = chosen
        case .click(let name):
            let candidates = try controls(in: state)
            guard let index = ScopedActionPolicy.resolve(name, in: candidates.map(\.control), hint: hint) else {
                throw ScopedActionError.unknown
            }
            bound = candidates[index]
        }
        if let goal {
            if case .type = intent {
                // A duplicate or replacement field appearing during inference
                // invalidates the formerly unambiguous choice.
                let items = try controls(in: state)
                guard let index = ScopedActionPolicy.resolve(goal.label, in: items.map(\.control), hint: nil),
                      same(items[index].node, bound.node) else { throw ScopedActionError.changed }
            }
            try verifyGoal(goal, bound, state)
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
        guard let old = selected else { throw ScopedActionError.changed }
        let fresh: Bound?
        if let direction = old.control.scroll {
            fresh = try controls(in: state).first(where: { $0.control.scroll == direction })
        } else {
            fresh = try inspect(old.node, in: state)
        }
        guard let bound = fresh, same(old.node, bound.node),
              ElementCheck.changed(old.info, bound.info) == nil, old.subrole == bound.subrole,
              old.control == bound.control else { throw ScopedActionError.changed }
        if piece == nil { try verifyPriorField(state) }
        try validateContext(bound, state)
        guard ProcessIdentity.of(target.id) == target.identity, uncovered(bound.control.point) else {
            throw ScopedActionError.changed
        }
        if piece != nil {
            let start = try insertionPoint(bound, state)
            guard start == caret else { throw ScopedActionError.selection }
            if requireEmpty { try verifyLength(bound, start) }
        }
        guard await check(), input == InputStamp(), !IsSecureEventInputEnabled() else {
            throw ScopedActionError.interrupted
        }
        try Task.checkCancellation()
        // A timeout or failed read-back is ambiguous. Never replay a write
        // or fall back to simulated key events or another attribute.
        let node = bound.node
        if let direction = bound.control.scroll {
            guard let page, piece == nil, intent == .scroll(direction), let rect = node.frame,
                  [rect.minX, rect.minY, rect.width, rect.height] == bound.info.frame else {
                throw ScopedActionError.changed
            }
            try page.verify()
            try Task.checkCancellation()
            guard await check(), !Task.isCancelled, node.perform("AXScrollToVisible") else {
                throw ScopedActionError.uncertain
            }
            let deadline = ContinuousClock.now + .milliseconds(850)
            repeat {
                try await Task.sleep(for: .milliseconds(40))
                guard await check() else { throw ScopedActionError.interrupted }
                _ = try current()
                if let moved = node.frame, direction.acknowledged(from: rect, to: moved, in: page.viewport) { return }
            } while ContinuousClock.now < deadline
            throw ScopedActionError.uncertain
        } else if let piece, let caret {
            if webField {
                // Chromium can acknowledge AXSelectedText without inserting.
                // Use AXValue only on a freshly verified, still-empty web
                // field. A second piece or a partial literal is never valid.
                guard automatic, requireEmpty, caret == 0, intent == .type(piece),
                      try insertionPoint(bound, state) == 0 else { throw ScopedActionError.notEmpty }
                try verifyLength(bound, 0)
                try Task.checkCancellation()
            }
            guard node.set(insertionAttribute, piece as CFString) else { throw ScopedActionError.uncertain }
            let end = caret + piece.utf16.count
            if page != nil {
                // Chromium may publish selection and length asynchronously.
                // Wait for acknowledgement only. Never replay a write.
                let deadline = ContinuousClock.now + .milliseconds(450)
                while (try? insertionPoint(bound, state)) != end || (try? verifyLength(bound, end)) == nil {
                    guard ContinuousClock.now < deadline else { throw ScopedActionError.uncertain }
                    try await Task.sleep(for: .milliseconds(25))
                    guard await check() else { throw ScopedActionError.interrupted }
                    _ = try current()
                }
            }
            guard (try? insertionPoint(bound, state)) == end else { throw ScopedActionError.uncertain }
            if requireEmpty { try verifyLength(bound, end) }
            self.caret = end
        } else if piece == nil {
            let success = bound.control.button ? node.perform(kAXPressAction) :
                node.set(kAXFocusedAttribute, kCFBooleanTrue)
            guard success else { throw ScopedActionError.uncertain }
        } else { throw ScopedActionError.changed }
    }
}
