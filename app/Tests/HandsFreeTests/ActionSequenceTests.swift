import FreefallClient
import Testing
@testable import FreefallHandsFree

@Suite struct ActionSequenceTests {
    private func parse(_ text: String, replacing previous: ScopedIntent? = nil) -> [ScopedIntent]? {
        ActionSequence.parse(text, correction: previous != nil, previous: previous)
    }

    @Test func acceptsOneThroughFiveExplicitSteps() {
        #expect(parse("Click Next.") == [.click("Next")])
        #expect(parse("Type: Lunch and coffee.") == [.type("Lunch and coffee")])
        for separator in [" then ", ", then ", ". Then ", " and then ", ", and then ", ". And then, "] {
            let spoken = "Click on the Search field" + separator + "type: Blue Sky" + separator + "Click Search."
            #expect(parse(spoken) == [.click("Search field"), .type("Blue Sky"), .click("Search")])
        }
        let five = "click Search field and type Café then click Search then click Next then click Back"
        #expect(parse(five) == [.click("Search field"), .type("Café"), .click("Search"), .click("Next"), .click("Back")])
        #expect(parse(five + " then click Help") == nil)
        #expect(parse("click Search and type blue") == nil)
        #expect(parse("type search field and type blue") == nil)
    }

    @Test func searchExpandsBeforeCountingTheBudget() {
        let search: [ScopedIntent] = [.click("search field"), .type("Green Hills"), .click("search button")]
        #expect(parse("Search for Green Hills.") == search)
        #expect(parse("Actually, search for Green Hills.", replacing: .type("old")) == search)
        #expect(parse("Search for Green Hills then click Next then click Help") == search + [.click("Next"), .click("Help")])
        #expect(parse("search for A then search for B") == nil)
        for request in ["search for", "search for.", "search for my password", "search for delete",
                        "search for A and search for B", "type a query and search for B"] {
            #expect(parse(request) == nil)
        }
    }

    @Test func onlyTheFirstCorrectionCanInheritAVerb() {
        #expect(parse("Actually, Green Hills, then click Search.", replacing: .type("old"))
                == [.type("Green Hills"), .click("Search")])
        #expect(parse("Actually, click Next then click Back.", replacing: .type("old"))
                == [.click("Next"), .click("Back")])
        #expect(parse("Actually, the blue one.", replacing: .click("Green")) == [.click("blue")])
        #expect(parse("Actually, blue then green.", replacing: .type("old")) == nil)
        #expect(parse("Click Next then click Back", replacing: .click("old")) == nil)
        #expect(parse("Actually, search for Green Hills") == nil)
        #expect(ActionSequence.parse("Actually, search for A", correction: true, previous: nil) == nil)
    }

    @Test func rejectsTheEntireRequestOnAnyBadClause() {
        for bad in ["", "then click Next", "click Next then", "click Next then then click Help",
                    "click Next then yes", "type hello then go ahead", "click Next then approve",
                    "click Search field then type blue then click Send", "click Next then click Delete",
                    "click Next then type my PIN", "click Next then press Enter", "click Next then stop",
                    "click Next then actually, click Green", "click Next then Freefall, click Blue",
                    "click Next, click Help", "click Next or click Back", "type hi then later",
                    "type “hello, then click Search”", "type he said 'hello then click Search'",
                    "type hello then click Search\"", "type hello\nthen click Help", "click Next then type a\u{200b}b",
                    "type " + String(repeating: "x", count: 161) + " then click Search",
                    "click " + String(repeating: " ", count: 1_024) + "Next"] {
            #expect(parse(bad) == nil, "\(bad)")
        }
        #expect(parse("type It's Monday, then click Search") == [.type("It's Monday"), .click("Search")])
    }
}
