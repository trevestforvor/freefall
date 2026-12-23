import AppKit
import FreefallCore
import Testing
@testable import FreefallClient

/// Synthetic URLs, roles and labels only. No browser or Accessibility access.
@Suite struct WebGoalPolicyTests {
    private typealias Policy = WebGoalPolicy

    @Test func browserRoutingRequiresAnExactKnownBundle() {
        func selected(_ bundle: String, _ name: String) -> Bool {
            GuideTarget(identity: ProcessIdentity(pid: 73, startSec: 100, startUsec: 2),
                        name: name, bundleID: bundle).usesWebGoals
        }
        for bundle in ["com.google.Chrome", "com.apple.Safari", "org.chromium.Chromium",
                       "com.brave.Browser", "com.microsoft.edgemac", "company.thebrowser.Browser"] {
            #expect(selected(bundle, "Browser"))
        }
        for bundle in ["", "com.apple.TextEdit", "com.apple.Safari.helper", "fake.com.google.Chrome",
                       "com.google.Chrome.helper", "org.mozilla.firefox", "ai.freefall.fixture"] {
            #expect(!selected(bundle, "Google Chrome"))
        }
    }

    @Test func httpsAndLoopbackFixturesOnly() throws {
        for raw in ["https://catalog.invalid/articles?q=blue%20sky#results",
                    "https://catalog.invalid:8443/search", "http://127.0.0.1:8080/", "http://localhost/search"] {
            let url = try #require(URL(string: raw))
            #expect(Policy.permits(url))
        }
        for raw in ["http://catalog.invalid/", "http://localhost.invalid/", "http://127.0.0.1.invalid/",
                    "http://127.0.0.1@catalog.invalid/", "https://user@catalog.invalid/",
                    "https://user:pass@catalog.invalid/", "/relative", "file:///tmp/page.html",
                    "about:blank", "chrome://settings/", "chrome-extension://abc/page.html",
                    "data:text/plain,search", "javascript:alert(1)"] {
            let url = try #require(URL(string: raw))
            #expect(!Policy.permits(url))
        }
    }

    @Test func sensitiveHostsPathsAndSinglePageRoutesAreIneligible() throws {
        for component in ["accounts.catalog.invalid/", "billing.catalog.invalid/", "catalog.invalid/auth",
                          "catalog.invalid/user/PaYmEnTs", "catalog.invalid/%63heckout", "catalog.invalid/cart",
                          "catalog.invalid/sign-in", "catalog.invalid/log-in", "catalog.invalid/sign-up",
                          "catalog.invalid/#/checkout", "catalog.invalid/#/%6Cogin",
                          "catalog.invalid/?page=checkout", "catalog.invalid/?route=%2Faccount%2Fsecurity"] {
            let url = try #require(URL(string: "https://" + component))
            #expect(!Policy.permits(url))
        }
    }

    private func name(_ raw: String, _ role: String, _ subrole: String = "", extra: String = "") -> String? {
        Policy.name(raw, role: role, subrole: subrole, metadata: raw + "\u{1F}\u{1F}\u{1F}\u{1F}" + extra)
    }

    @Test func searchAliasesBecomeOneCanonicalFieldAndCannotBypassAmbiguity() throws {
        let canonical = [" Search  BOX ", "Site Search", "Search documentation", "Search this site"]
        for alias in canonical {
            #expect(name(alias, "AXTextField") == "search")
            #expect(name(alias, "AXComboBox") == "search")
        }
        #expect(name("", "AXTextField", "AXSearchField") == "search")
        #expect(name("", "AXSearchField") == "search")
        #expect(name("Notes", "AXTextArea") == "notes")
        #expect(name("Grid View", "AXButton") == "grid view")
        #expect(name("Search", "AXButton") == "search")
        let fields = try canonical.prefix(2).map { alias in
            let field = try #require(name(alias, "AXTextField"))
            return ScopedActionPolicy.Control(name: field, button: false, bounds: .zero)
        }
        for index in fields.indices {
            #expect(ScopedActionPolicy.goalLabel(at: index, in: fields, metadata: canonical[index]) == nil)
        }
    }

    @Test func searchAliasesRemainScopedToTheirAccessibleRole() {
        for label in ["Search…", "Search products...", "Search the site"] {
            #expect(name(label, "AXTextField") == "search")
        }
        #expect(name("Filter results…", "AXTextField") == "filter")
        #expect(name("Search Example Collections", "AXTextField", "AXSearchField") == "search")
        #expect(name("Search Example Collections", "AXTextField") == nil)
        #expect(name("Search and replace", "AXSearchField") == nil)
        #expect(name("Search passwords", "AXSearchField") == nil)
        #expect(name("Search Example Collections", "AXButton") == nil)
        #expect(name("Filter results", "AXButton") == nil)
    }

    @Test func browserInsertionIsOneLiteralAndNativeTypingRemainsInterruptible() {
        let literal = "blue sky and green hills"
        #expect(ScopedActionPolicy.parts(.type(literal), webField: true) == [literal])
        #expect(ScopedActionPolicy.parts(.click("search button"), webField: true) == [nil])
        let pieces = ScopedActionPolicy.parts(.type(literal)).compactMap { $0 }
        #expect(pieces.count > 1 && pieces.joined() == literal)
    }

    @Test func accessibilityRequestsAreBalancedAndRespectExistingSettings() {
        var requests = [Bool]()
        for value in [true, nil] as [Bool?] {
            let unchanged = BrowserGoalAccess(alreadyEnabled: value) { requests.append($0); return .success }
            #expect(unchanged == nil && requests.isEmpty)
        }
        for result in [AXError.success, .notImplemented] {
            requests = []
            var access = BrowserGoalAccess(alreadyEnabled: false) { requests.append($0); return result }
            #expect(access != nil && requests == [true])
            access = nil
            #expect(requests == [true, false])
        }
        requests = []
        let rejected = BrowserGoalAccess(alreadyEnabled: false) { requests.append($0); return .attributeUnsupported }
        #expect(rejected == nil && requests == [true])
    }

    @Test func rolesAndNamesCannotBeInterchanged() {
        for role in ["AXLink", "AXStaticText", "AXToolbar", "AXMenuItem", "AXCheckBox", "AXGroup", "AXWebArea"] {
            #expect(name("Search", role) == nil)
        }
        for label in ["", "Next", "Continue", "Confirm", "Submit", "Send", "Open", "Buy", "Download",
                      "Save", "Delete", "Allow", "Search now", "Search Box", "Title", "Search and replace"] {
            #expect(name(label, "AXButton") == nil)
        }
        #expect(name("Search", "AXButton", "AXCloseButton") == nil)
        #expect(name("Search", "AXTextField", "AXSecureTextField") == nil)
        #expect(name("Title", "AXComboBox") == nil)
        #expect(name("Notes", "AXSearchField") == nil)
        #expect(name("Notes", "AXTextField", "AXSearchField") == nil)
        #expect(name("Grid View", "AXTextField") == nil)
        #expect(name("", "AXTextField") == nil)
    }

    @Test func hiddenMetadataCanVetoEvenAnAllowedDisplayName() {
        for extra in ["password", "user_name", "sign-in", "credit-card", "api-key", "one time code",
                      "e-mail", "shippingAddress", "checkout", "sendMessage", "command", "upload",
                      "delete", "authToken", "se\u{200B}arch", String(repeating: "é", count: 301)] {
            for role in ["AXTextField", "AXButton", "AXComboBox"] {
                #expect(name("Search", role, extra: extra) == nil)
            }
        }
    }
}
