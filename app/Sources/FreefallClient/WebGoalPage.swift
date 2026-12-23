import AppKit
import ApplicationServices
import FreefallCore

public extension GuideTarget {
    /// Only browsers with a known macOS document Accessibility hierarchy.
    /// An unrecognized app never opts in by displaying an AXWebArea.
    var usesWebGoals: Bool {
        SecureFieldMask.chromiumBrowsers.contains(bundleID) || bundleID == "com.apple.Safari"
    }
}

public enum WebGoalError: LocalizedError {
    case page, changed, unsafe, noControls

    public var errorDescription: String? {
        switch self {
        case .page: return "Focus a loaded web page. The browser must expose the page to macOS Accessibility."
        case .changed: return "The page changed. Check the result and restart Goals on the intended page."
        case .unsafe: return "Use a trusted HTTPS page without sensitive fields, dialogs or embedded frames."
        case .noControls: return "No supported page controls are visible. Try an empty search box or a view button."
        }
    }
}

enum WebGoalPolicy {
    // A URL is an additional local identity check, never a model input.
    static func permits(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.scheme == "https" || (parts.scheme == "http" && ["127.0.0.1", "localhost", "[::1]"].contains(host))
        else { return false }
        let route = [host, parts.path, parts.query ?? "", parts.fragment ?? ""].joined(separator: "/")
        let tokens = route.lowercased().split { !$0.isLetter }.map(String.init)
        let phrases = zip(tokens, tokens.dropFirst()).map(+)
        let blockedPairs: Set<String> = ["signin", "login", "logout", "signout", "signup", "checkout", "resetpassword"]
        guard blockedPairs.isDisjoint(with: phrases) else { return false }
        return Set(tokens).isDisjoint(with: ["signin", "login", "logout", "auth", "oauth", "password",
            "account", "accounts", "wallet", "banking", "billing", "payment", "payments", "checkout", "cart",
            "transfer", "admin", "authorize", "settings", "security", "reset", "register", "signup"])
    }

    /// Reuse only the unambiguous, low-impact portion of the native vocabulary.
    /// No general next/confirm, links, menus, or focus on an arbitrary editor.
    static func name(_ raw: String, role: String, subrole: String, metadata: String) -> String? {
        let normalized = ScopedActionPolicy.normalized(raw)
        guard !ScopedActionPolicy.sensitive(metadata), metadata.utf8.count <= 600,
              !metadata.unicodeScalars.contains(where: { $0.properties.isDefaultIgnorableCodePoint }) else { return nil }
        let compact = metadata.lowercased().filter(\.isLetter)
        guard !["email", "username", "address", "telephone", "fullname", "card", "credit", "debit", "payment",
                "signin", "signup", "login", "password", "auth", "passkey", "upload", "send", "message", "postcomment",
                "submitorder", "subscribe", "security", "checkout", "download", "execute", "command", "console",
                "transfer", "purchase", "publish", "delete", "remove", "secret", "token", "onepassword"]
            .contains(where: compact.contains) else { return nil }
        if role == "AXButton" {
            guard subrole.isEmpty, ["search", "find", "show details", "hide details", "show sidebar", "hide sidebar",
                  "list view", "grid view", "gallery view", "expand", "collapse", "zoom in", "zoom out"]
                .contains(normalized) else { return nil }
            return normalized
        }
        guard ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"].contains(role),
              ["", "AXSearchField", "AXTextField", "AXTextArea"].contains(subrole) else { return nil }
        let fieldName = normalized.trimmingCharacters(in: CharacterSet(charactersIn: ".… "))
        let isSearch = role == "AXSearchField" || subrole == "AXSearchField"
        if ["search", "search field", "search box", "search query", "site search", "search site", "search this site",
            "search documentation", "search docs", "search products", "search articles", "search the site",
            "search for products", "search for articles", "search for a product"].contains(fieldName) ||
            (isSearch && normalized.isEmpty) { return "search" }
        // A site often puts its own name after "Search" on a semantic
        // search input. Accept a short name, never a sentence or a command.
        if isSearch && fieldName.hasPrefix("search ") {
            let words = fieldName.dropFirst(7).split(separator: " ")
            if (1...3).contains(words.count), words.allSatisfy({ $0.allSatisfy(\.isLetter) }),
               !words.contains(where: { ["and", "then", "or", "replace", "submit"].contains($0) }) {
                return "search"
            }
        }
        if role == "AXTextField", subrole.isEmpty, ["filter results", "filter items", "filter list"].contains(fieldName) {
            return "filter"
        }
        guard role != "AXComboBox", role != "AXSearchField", subrole != "AXSearchField",
              ["find", "filter", "title", "description", "text", "notes", "body"].contains(normalized) else { return nil }
        return normalized
    }
}

/// Identity and location live only in this process. AXUIElement references
/// are immutable. All live AX work runs away from the UI actor.
public struct WebGoalPage: @unchecked Sendable {
    let target: GuideTarget
    let window: AXUIElement
    let root: AXUIElement
    let address: String
    let viewport: CGRect

    func matches(_ other: Self) -> Bool {
        target == other.target && CFEqual(window, other.window) && CFEqual(root, other.root) &&
            address == other.address && viewport == other.viewport
    }

    /// A new Chromium tab builds the basic AX tree on the first role query.
    static func requestDocument(_ app: AXNode) {
        _ = app.role
        _ = app.focused
    }

    static func read(_ target: GuideTarget) throws -> Self {
        try Task.checkCancellation()
        guard target.usesWebGoals, AXPermission.trusted, ProcessIdentity.of(target.id) == target.identity else {
            throw WebGoalError.changed
        }
        let app = AXNode.application(pid: target.id)
        AXUIElementSetMessagingTimeout(app.element, 0.15)
        guard app.attr(kAXFrontmostAttribute) as? Bool == true, let w = app.node(kAXFocusedWindowAttribute),
              w.pid == target.id, w.subrole == "AXStandardWindow", w.attr(kAXModalAttribute) as? Bool != true,
              let bounds = w.frame, var cursor = app.focused else { throw WebGoalError.page }
        var page: AXNode?
        var view = bounds
        // Starting at focus excludes background tabs, the omnibox and toolbars.
        for _ in 0..<48 {
            try Task.checkCancellation()
            guard cursor.pid == target.id else { throw WebGoalError.changed }
            AXUIElementSetMessagingTimeout(cursor.element, 0.12)
            if CFEqual(cursor.element, w.element) {
                guard let page, let url = page.attr(kAXURLAttribute) as? URL, let rect = page.frame,
                      page.node(kAXWindowAttribute).map({ CFEqual($0.element, w.element) }) == true,
                      !page.children.isEmpty else { throw WebGoalError.page }
                let viewport = view.intersection(rect)
                guard WebGoalPolicy.permits(url), viewport.width >= 120, viewport.height >= 80,
                      !viewport.isNull, viewport.minY > bounds.minY,
                      SecureFieldMask.checkPage(page.element, Executor.focusAX) == .clean else {
                    throw WebGoalError.unsafe
                }
                return Self(target: target, window: w.element, root: page.element, address: url.absoluteString,
                            viewport: viewport)
            }
            let role = cursor.role, subrole = cursor.subrole
            guard !role.isEmpty, !ElementContext.isSecure(role: role, subrole: subrole),
                  ElementContext.layer(role: role, subrole: subrole) == nil,
                  !["AXToolbar", "AXMenuBar", "AXMenuItem", "AXSheet", "AXTabGroup"].contains(role)
            else { throw WebGoalError.unsafe }
            if role == "AXWebArea" {
                guard page == nil else { throw WebGoalError.unsafe }
                page = cursor
            } else if page != nil, role == "AXScrollArea", let rect = cursor.frame {
                view = view.intersection(rect)
            }
            guard let parent = cursor.parent else { throw WebGoalError.page }
            cursor = parent
        }
        throw WebGoalError.page
    }

    func validate(_ other: Self) throws {
        guard matches(other) else { throw WebGoalError.changed }
    }

    func verify() throws {
        do {
            try validate(Self.read(target))
        } catch WebGoalError.page {
            throw WebGoalError.changed
        }
    }
}

/// A Chromium button may be visible in basic mode but have no AXPress.
/// Request complete controls once for this browser process, never system-wide.
/// Chrome handles this attribute before forwarding it to AppKit, so the OS
/// can return notImplemented even when Chrome received the request.
/// See chrome/browser/chrome_browser_application_mac.mm in Chromium.
final class BrowserGoalAccess {
    private let release: () -> Void
    let readyAt: ContinuousClock.Instant

    init?(alreadyEnabled: Bool?, set: @escaping (Bool) -> AXError) {
        guard alreadyEnabled == false else { return nil }
        let result = set(true)
        guard result == .success || result == .notImplemented else { return nil }
        // Chrome coalesces assistive technology requests for two seconds.
        readyAt = .now + .milliseconds(2400)
        release = { _ = set(false) }
    }

    convenience init?(target: GuideTarget, app: AXNode) {
        guard SecureFieldMask.chromiumBrowsers.contains(target.bundleID),
              app.pid == target.id, app.attr(kAXFrontmostAttribute) as? Bool == true,
              ProcessIdentity.of(target.id) == target.identity else { return nil }
        let key = "AXEnhancedUserInterface"
        self.init(alreadyEnabled: app.attr(key) as? Bool) { enabled in
            guard ProcessIdentity.of(target.id) == target.identity else { return .invalidUIElement }
            return AXUIElementSetAttributeValue(app.element, key as CFString,
                                              enabled ? kCFBooleanTrue : kCFBooleanFalse)
        }
    }

    deinit { release() }
}

/// Retained across speech interruption and replacement goals. Only ending
/// the listening session permits a new tab/document to become the target.
public actor WebGoalSession {
    typealias Reader = @Sendable (GuideTarget) async throws -> WebGoalPage
    private let read: Reader
    private var pinned: WebGoalPage?
    private var browserAccess: BrowserGoalAccess?
    private var requestedAccess = false

    public init() {
        read = { target in
            SecureFieldMask.enableManualAccessibility(pid: target.id)
            defer { SecureFieldMask.restoreManualAccessibility() }
            return try WebGoalPage.read(target)
        }
    }

    init(read: @escaping Reader) { self.read = read }

    public func beforeCapture(_ target: GuideTarget) async throws -> WebGoalPage {
        // Chrome can populate its AX document lazily. Wait only while first
        // attaching, never poll for a different document after a tab change.
        if let pinned {
            guard pinned.target == target else { throw WebGoalError.changed }
            try await check()
            return pinned
        }
        try Task.checkCancellation()
        if !requestedAccess, SecureFieldMask.chromiumBrowsers.contains(target.bundleID),
           ProcessIdentity.of(target.id) == target.identity {
            let app = AXNode.application(pid: target.id)
            AXUIElementSetMessagingTimeout(app.element, 0.15)
            WebGoalPage.requestDocument(app)
            browserAccess = BrowserGoalAccess(target: target, app: app)
            requestedAccess = true
        }
        if let ready = browserAccess?.readyAt, ContinuousClock.now < ready {
            try await Task.sleep(until: ready, clock: .continuous)
        }
        for attempt in 0...15 {
            do {
                try Task.checkCancellation()
                let page = try await read(target)
                try Task.checkCancellation()
                guard page.target == target else { throw WebGoalError.changed }
                try pinned?.validate(page)
                pinned = page
                return page
            } catch WebGoalError.page where attempt < 15 {
                try await Task.sleep(for: .milliseconds(160))
            }
        }
        throw WebGoalError.page
    }

    public func share(_ frame: CapturedFrame, controls: [GoalControl], first: Bool) async throws -> CapturedFrame {
        try Task.checkCancellation()
        guard let pinned else { throw WebGoalError.page }
        if controls.isEmpty && first { throw WebGoalError.noControls }
        let shared = try WebGoalFrame.mask(frame, viewport: pinned.viewport)
        try await check()
        return shared
    }

    public func check() async throws {
        try Task.checkCancellation()
        guard let pinned else { throw WebGoalError.page }
        do {
            try pinned.validate(await read(pinned.target))
        } catch WebGoalError.page {
            throw WebGoalError.changed
        }
        try Task.checkCancellation()
    }
}
