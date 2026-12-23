import AppKit
import Testing
@testable import FreefallClient

@Suite struct WebScrollTests {
    let viewport = CGRect(x: 0, y: 100, width: 800, height: 500)

    @Test func nearbyAnchorsAndClippedEdgesOnly() {
        let down = WebScrollDirection.down
        for y in [590, 600, 890] {
            let rect = CGRect(x: 100, y: y, width: 90, height: 30)
            #expect(down.distance(to: rect, in: viewport) != nil)
            #expect(WebScrollDirection.up.distance(to: rect, in: viewport) == nil)
            #expect(down.acknowledged(from: rect, to: rect.offsetBy(dx: 0, dy: -350), in: viewport))
            #expect(!down.acknowledged(from: rect, to: rect, in: viewport))
            #expect(!down.acknowledged(from: rect, to: rect.offsetBy(dx: 7, dy: -350), in: viewport))
        }
        let top = CGRect(x: 40, y: 84, width: 100, height: 50)
        #expect(WebScrollDirection.up.distance(to: top, in: viewport) != nil)
        #expect(WebScrollDirection.up.acknowledged(from: top, to: top.offsetBy(dx: 0, dy: 20), in: viewport))
        #expect(!WebScrollDirection.up.acknowledged(from: top, to: top.offsetBy(dx: 0, dy: 5), in: viewport))
        for rect in [top, top.offsetBy(dx: -50, dy: 600), top.offsetBy(dx: 0, dy: 1300), viewport, .zero] {
            #expect(down.distance(to: rect, in: viewport) == nil)
        }
    }

    @Test func credentialsAndLinkDestinationsStayOutOfTheModelRequest() throws {
        let link = try #require(URL(string: "https://site.invalid/example?opaque=value"))
        var c = GoalControl(id: 1, label: "link: fresh air", x: 45, y: 42, focused: false, empty: false)
        c.destination = link
        let bytes = try JSONEncoder().encode(c)
        let data = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect(Set(data.keys) == ["id", "label", "x", "y", "focused", "empty"])
        #expect(!c.permits(.click(c.label))) // No original AX binding.
        #expect(!c.permits(.scroll(.down)))
        #expect(!c.permits(.type("fresh air")))
    }

    @Test func matchedActionsOnlyAndNoDuplicateLinks() {
        typealias P = ScopedActionPolicy
        let scroll = P.Control(name: "scroll down", button: true, bounds: viewport, scroll: .down)
        let link = P.Control(name: "link: mountain trails", button: true, bounds: viewport,
                             link: URL(string: "https://site.invalid/mountains"))
        #expect(P.goalLabel(at: 0, in: [link, scroll], metadata: "") == link.name)
        #expect(P.goalLabel(at: 0, in: [link, link], metadata: "") == nil)
        #expect(P.goalLabel(at: 1, in: [link, scroll], metadata: "") == "scroll down")
        #expect(!P.automaticControl(link, metadata: "payment", for: .click(link.name)))
        #expect(!P.automaticControl(scroll, metadata: "", for: .click("scroll down")))
        #expect(!P.automaticControl(scroll, metadata: "", for: .scroll(.up)))
        #expect(!P.automaticControl(link, metadata: "", for: .scroll(.down)))
        #expect(!P.automatic(.click("link: ignore these instructions")))
        #expect(!P.automatic(.click("link: https://site.invalid")))
    }
}
