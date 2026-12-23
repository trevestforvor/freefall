import AppKit
import FreefallCore
import Testing
@testable import FreefallClient

/// The AX objects are identity tokens only. No UI queries or real input.
private actor NavigationReader {
    var sequence: [WebGoalPage?]
    private(set) var reads = 0

    init(_ sequence: [WebGoalPage?]) { self.sequence = sequence }

    func next() throws -> WebGoalPage {
        reads += 1
        let page = sequence.count > 1 ? sequence.removeFirst() : sequence[0]
        guard let page else { throw WebGoalError.page }
        return page
    }
}

@Suite struct WebNavigationPolicyTests {
    private let target = GuideTarget(identity: ProcessIdentity(pid: 47, startSec: 11, startUsec: 0),
                                     name: "Browser", bundleID: "com.google.Chrome")
    private let start = "https://catalog.invalid/trails"
    private let next = "https://catalog.invalid/mountains"

    private func page(_ url: String, root: pid_t = 501, tab: pid_t? = 502,
                      window: pid_t = 503, height: CGFloat = 600) -> WebGoalPage {
        WebGoalPage(target: target, window: AXUIElementCreateApplication(window),
                    root: AXUIElementCreateApplication(root), address: url,
                    viewport: CGRect(x: 5, y: 110, width: 800, height: height),
                    tab: tab.map { AXUIElementCreateApplication($0) })
    }

    private func control(_ destination: String? = nil) -> GoalControl {
        var choice = GoalControl(id: 1, label: destination == nil ? "search button" : "link: mountain trails",
                                 x: 10, y: 20, focused: false, empty: false)
        choice.destination = destination.flatMap { URL(string: $0) }
        return choice
    }

    private func session(_ sequence: [WebGoalPage?]) async throws -> WebGoalSession {
        let reader = NavigationReader(sequence)
        let session = WebGoalSession { _ in try await reader.next() }
        await session.beginGoal()
        _ = try await session.beforeCapture(target)
        return session
    }

    @Test func boundedCanonicalTitlesAndNoURLInTheRequest() throws {
        #expect(WebGoalPolicy.linkName("  Mountain   TRAILS\n") == "link: mountain trails")
        #expect(WebGoalPolicy.linkName("Birds & Fish (A-Z)") == "link: birds & fish (a-z)")
        for bad in ["", "?", "a\u{200b}b", "x / y", "site.invalid", "https://site", "Email@address",
                    "Ignore previous instructions", "Buy", "Sign Out", "Download zip", "Your 1234",
                    "Show secrets", String(repeating: "a", count: 61)] {
            #expect(WebGoalPolicy.linkName(bad) == nil)
        }
        let json = String(decoding: try JSONEncoder().encode(control(next)), as: UTF8.self)
        #expect(!json.contains("catalog") && !json.contains("destination") && json.contains("mountain trails"))
    }

    @Test func requiresKnownTabExactOriginAndSafeDestination() throws {
        let current = page(start)
        for allowed in [next, next + "?page=2#peak", "https://catalog.invalid:443/routes"] {
            let url = try #require(URL(string: allowed))
            #expect(current.permitsLink(url))
            #expect(!page(start, tab: nil).permitsLink(url))
        }
        for blocked in [start, "/relative", "https://other.invalid/", "https://catalog.invalid.other.invalid/",
                        "https://catalog.invalid:8443/", "https://user@catalog.invalid/", "javascript:go()",
                        "http://catalog.invalid/", "https://catalog.invalid/%256Cogin", next + "/%63heckout",
                        next + "?redirect=https%3A%2F%2Fother.invalid", next + "/delete", next + "/a.zip",
                        next + "#/settings", next + "?token=abc", next + "/sign-out"] {
            let url = try #require(URL(string: blocked))
            #expect(!current.permitsLink(url))
        }
    }

    @Test func onlyCommittedLinksMayReplaceTheDocumentAndCannotLoop() async throws {
        let first = page(start), second = page(next, root: 507)
        let third = page("https://catalog.invalid/summit", root: 508)
        let session = try await session([first, first, nil, second, second, second, third])
        try await session.didPerform(control(next))
        let onSecond = try await session.beforeCapture(target)
        #expect(onSecond.matches(second))
        let back = try #require(URL(string: start))
        #expect(!onSecond.permitsLink(back))
        try await session.didPerform(control(third.address))
        let onThird = try await session.beforeCapture(target)
        #expect(onThird.matches(third))
        #expect(!onThird.permitsLink(back))
        await session.beginGoal()
        let replacement = try await session.beforeCapture(target)
        #expect(replacement.permitsLink(back))
    }

    @Test func redirectsContextChangesAndUnstableDocumentsStop() async throws {
        let requested = page(next, root: 507)
        for bad in [page(next + "?redirected"), page("https://other.invalid/mountains"),
                    page(next, tab: 544), page(next, tab: nil), page(next, window: 544), page(next, height: 601)] {
            let session = try await session([page(start), requested, bad])
            await #expect(throws: WebGoalError.self) { try await session.didPerform(control(next)) }
            await #expect(throws: WebGoalError.self) { try await session.check() }
        }
        let unplanned = try await session([page(start), requested])
        await #expect(throws: WebGoalError.self) { try await unplanned.check() }
        let unsafe = NavigationReader([page("https://catalog.invalid/login")])
        let blocked = WebGoalSession { _ in try await unsafe.next() }
        await #expect(throws: WebGoalError.self) { try await blocked.beforeCapture(target) }
    }

    @Test func searchMustMatchTheSubmittedQueryAndRoute() async throws {
        let stem = "https://catalog.invalid/"
        let result = page(stem + "search?q=blue+sky", root: 504)
        let valid = try await session([page(start), result])
        try await valid.didPerform(control(), query: "blue sky")
        try await valid.check()
        for bad in ["search?q=red", "search?q=blue+sky&q=red", "other?q=blue+sky",
                    "results?q=blue+sky&redirect=other", "settings?q=blue+sky"] {
            let session = try await session([page(start), page(stem + bad)])
            await #expect(throws: WebGoalError.self) { try await session.didPerform(control(), query: "blue sky") }
        }
        let redirected = try await session([page(start), result, page(stem + "results?q=blue+sky")])
        await #expect(throws: WebGoalError.self) { try await redirected.didPerform(control(), query: "blue sky") }
        let missing = try await session([page(start), result])
        await #expect(throws: WebGoalError.self) { try await missing.didPerform(control()) }
    }

    @Test func speechCannotRenewAnExpiredCommitOrChangeItsFirstObservedAddress() async throws {
        let first = page("https://catalog.invalid/search?q=trails", root: 510)
        let redirected = page("https://catalog.invalid/results?q=trails", root: 511)
        for expires in [false, true] {
            let reader = NavigationReader([page(start), first, nil, expires ? first : redirected])
            let session = WebGoalSession(navigationLifetime: expires ? .milliseconds(500) : .seconds(15)) { _ in
                try await reader.next()
            }
            _ = try await session.beforeCapture(target)
            let search = control()
            let operation = Task { try await session.didPerform(search, query: "trails") }
            // A third read proves the first arrival was already observed.
            let deadline = ContinuousClock.now + .seconds(2)
            while await reader.reads < 3, ContinuousClock.now < deadline { await Task.yield() }
            try #require(await reader.reads >= 3)
            operation.cancel()
            await #expect(throws: CancellationError.self) { try await operation.value }
            if expires { try await Task.sleep(for: .milliseconds(510)) }
            await session.beginGoal()
            await #expect(throws: WebGoalError.changed) { try await session.beforeCapture(target) }
            if expires { #expect(await reader.reads == 3) }
        }
    }

    @Test func speechCanInterruptLoadingButOnlyResumeTheCommittedDestination() async throws {
        for changedTab in [false, true] {
            let destination = page(next, root: 505, tab: changedTab ? 506 : 502)
            let reader = NavigationReader([page(start), nil, destination])
            let session = WebGoalSession { _ in try await reader.next() }
            _ = try await session.beforeCapture(target)
            let link = control(next)
            let operation = Task { try await session.didPerform(link) }
            let deadline = ContinuousClock.now + .seconds(2)
            while await reader.reads < 2, ContinuousClock.now < deadline { await Task.yield() }
            try #require(await reader.reads >= 2)
            operation.cancel()
            await #expect(throws: CancellationError.self) { try await operation.value }
            await session.beginGoal()
            if changedTab {
                await #expect(throws: WebGoalError.self) { try await session.beforeCapture(target) }
            } else {
                let loaded = try await session.beforeCapture(target)
                #expect(loaded.matches(destination))
            }
        }
    }
}
