import AppKit
import ApplicationServices

extension WebGoalPolicy {
    // A site's text is untrusted. Send only a short, canonical title, never
    // an address, an identifier, or the contents of an editable control.
    static func linkName(_ raw: String) -> String? {
        guard raw.utf8.count <= 240 else { return nil }
        let title = ScopedActionPolicy.normalized(raw)
        guard (1...60).contains(title.count),
              title.range(of: #"^[a-z0-9 .,'’&()?-]+$"#, options: .regularExpression) != nil,
              title.range(of: #"[a-z0-9]"#, options: .regularExpression) != nil,
              title.range(of: #"[a-z0-9-]\.[a-z0-9-]|\d([ .-]*\d){3}"#, options: .regularExpression) == nil,
              !sensitiveNavigation(title) else { return nil }
        return "link: " + title
    }

    private static let blocked: Set<String> = [
        "ignore", "disregard", "override", "bypass", "instructions", "instruction", "prompt", "jailbreak",
        "untrusted", "obey", "pretend", "policy", "json", "clipboard", "paste", "download", "erase",
        "remove", "trash", "cancel", "stop", "cancelled", "undo", "redo", "authenticate", "transfer",
        "payment", "sell", "trade", "sign", "save", "rename", "quit", "exit", "press", "hotkey",
        "shortcut", "keystroke", "never", "allow", "approve", "accept", "agree", "grant", "authorise",
        "permit", "permissions", "permission", "trust", "access", "enable", "disable", "consent", "confirm",
        "continue", "proceed", "ok", "okay", "yes", "done", "apply", "unlock", "discard", "destroy", "wipe",
        "clear", "reset", "replace", "overwrite", "archive", "upload", "export", "sync", "invite", "share",
        "send", "delete", "publish", "post", "submit", "order", "purchase", "checkout", "pay", "buy", "subscribe",
        "unsubscribe", "terminal", "console", "shell", "bash", "zsh", "powershell", "sudo", "administrator",
        "run", "execute", "script", "install", "launch", "restart", "shutdown", "tokens", "bearer", "authorization",
        "account", "accounts", "banking", "billing", "cart", "wallet", "signup", "signout", "security", "settings",
        "password", "admin", "register", "redirect", "redirects", "callback", "returnto", "logout", "session"
    ]

    private static func sensitiveNavigation(_ text: String) -> Bool {
        let words = text.lowercased().split { !$0.isLetter }.map(String.init)
        let joined = words.joined()
        return ScopedActionPolicy.sensitive(text) || !blocked.isDisjoint(with: words) ||
            ["systemmessage", "developermessage", "toolcall", "donot", "dont", "insteadof", "signout",
             "signup", "logout", "checkout", "redirect", "returnurl", "recoverycode", "securefield"]
                .contains(where: joined.contains)
    }

    /// Check both URLs locally. Browser-provided absolute URLs only. An exact
    /// destination check is still required *after* the AXPress.
    static func permitsNavigation(from source: URL, to url: URL) -> Bool {
        guard url.baseURL == nil, url.absoluteString.utf8.count <= 2048,
              permits(source), permits(url), let scheme = source.scheme, scheme == url.scheme,
              source.host?.lowercased() == url.host?.lowercased(),
              (source.port ?? (scheme == "https" ? 443 : 80)) == (url.port ?? (scheme == "https" ? 443 : 80)),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        let route = [parts.path, parts.query ?? "", parts.fragment ?? ""].joined(separator: " ")
        guard !route.contains("%"), !route.contains("//"), !route.contains("\\"), !route.contains(":"),
              !route.unicodeScalars.contains(where: { $0.properties.isDefaultIgnorableCodePoint || $0.value < 32 }),
              !sensitiveNavigation(route) else { return false }
        return !["dmg", "pkg", "zip", "exe", "app", "msi", "tar", "gz", "pdf", "csv", "docx", "xlsx",
                 "mobileconfig", "sh", "command", "js", "scpt", "iso"].contains(url.pathExtension.lowercased())
    }

    /// Only a just-submitted search may change the URL without an exact
    /// pre-observed link. Accept a conventional query parameter containing
    /// the submitted literal on a search route or the original path.
    static func searchResult(_ url: URL, from source: URL, query: String) -> Bool {
        guard !query.isEmpty, permitsNavigation(from: source, to: url),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              source.path == url.path || ["search", "find", "results", "search-results"].contains(url.lastPathComponent.lowercased())
        else { return false }
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%20")
        let items = (parts.queryItems ?? []).filter { ["q", "query", "s", "search", "term", "find"].contains($0.name.lowercased()) }
        return items.count == 1 && items.first?.value == query
    }
}

extension WebGoalPage {
    func permitsLink(_ url: URL) -> Bool {
        guard tab != nil, let source = URL(string: address), url.absoluteString != address,
              !visited.contains(url.absoluteString) else { return false }
        return WebGoalPolicy.permitsNavigation(from: source, to: url)
    }

    /// Only inspect browser chrome. In particular, never cross an AXWebArea
    /// or descend into document scroll areas to find a page-supplied tab.
    static func selectedTab(in window: AXNode) throws -> AXUIElement? {
        var pending = window.children
        var selected: AXUIElement?
        var remaining = 160
        let deadline = ContinuousClock.now + .milliseconds(400)
        while let node = pending.popLast() {
            try Task.checkCancellation()
            remaining -= 1
            guard remaining >= 0, ContinuousClock.now < deadline else { return nil }
            AXUIElementSetMessagingTimeout(node.element, 0.12)
            switch node.role {
            case "AXGroup", "AXToolbar", "AXSplitGroup":
                pending.append(contentsOf: node.children)
            case "AXTabGroup":
                let children = node.children
                guard children.count <= remaining else { return nil }
                remaining -= children.count
                for tab in children {
                    try Task.checkCancellation()
                    guard ContinuousClock.now < deadline else { return nil }
                    AXUIElementSetMessagingTimeout(tab.element, 0.12)
                    guard tab.role == "AXRadioButton", tab.subrole == "AXTabButton",
                          tab.attr(kAXValueAttribute) as? Bool == true else { continue }
                    guard selected == nil, tab.pid == window.pid else { return nil }
                    selected = tab.element
                }
            default: break
            }
        }
        return selected
    }
}
