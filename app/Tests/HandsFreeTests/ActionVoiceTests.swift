import Foundation
import FreefallClient
import Testing
@testable import FreefallHandsFree

@Suite struct ActionVoiceTests {
    private func parse(_ text: String, replacing previous: ScopedIntent? = nil) -> ScopedIntent? {
        ActionVoice.parse(text, correction: previous != nil, previous: previous)
    }

    @Test func namesOneVisibleObject() {
        #expect(parse("click Search") == .click("Search"))
        #expect(parse("CLICK the search field.") == .click("search field"))
        #expect(parse("Click on the Blue button.") == .click("Blue button"))
        #expect(parse("Click “Collections”.") == .click("Collections"))
        #expect(parse("click Next") == .click("Next"))
        #expect(parse("click the Next button") == .click("Next button"))
        #expect(parse("click New Tab") == .click("New Tab"))
        #expect(parse("click the Format button") == .click("Format button"))
    }

    @Test func usesOnlyTheSpokenLiteralAndPreservesItsCasing() {
        #expect(parse("Type. Meeting tomorrow.") == .type("Meeting tomorrow"))
        #expect(parse("type.example") == nil)
        #expect(parse("type hello world") == .type("hello world"))
        #expect(parse("Type: Hello, world.") == .type("Hello, world"))
        #expect(parse("type “Hello, world.”") == .type("Hello, world."))
        #expect(parse("type \"My Notes\".") == .type("My Notes"))
        #expect(parse("TYPE It's Café time!") == .type("It's Café time!"))
        #expect(parse("type: Meet at 3:45?") == .type("Meet at 3:45?"))
        for prose in ["Meeting tomorrow at noon", "notes for next week", "action items for Monday",
                      "the quick brown fox jumps over the lazy dog", "hello, how are you?",
                      "Lunch and coffee at noon", "Red, green and blue!"] {
            #expect(parse("type \(prose)") == .type(prose))
        }
    }

    @Test func requiresAClearCorrectionAndSameSessionContext() {
        #expect(ActionVoice.parse("Actually, blue", correction: true, previous: nil) == nil)
        #expect(ActionVoice.parse("Actually, click Blue", correction: true, previous: nil) == nil)
        #expect(ActionVoice.parse("Actually, green", correction: false, previous: .click("Blue")) == nil)
        #expect(parse("click Search", replacing: .click("Blue")) == nil)
        #expect(parse("Actually, click the search field.", replacing: .type("red")) == .click("search field"))
        #expect(parse("Actually, type green.", replacing: .click("Blue")) == .type("green"))
        #expect(parse("Actually, the blue one.", replacing: .click("Green")) == .click("blue"))
        #expect(parse("Actually the blue one.", replacing: .type("red")) == .type("the blue one"))
        #expect(parse("Actually, New wording.", replacing: .type("old")) == .type("New wording"))
    }

    @Test func cannotApproveOrReplayAnActionByVoice() {
        for phrase in ["yes", "OK", "confirm.", "continue", "approve", "go ahead", "do it", "again",
                       "never", "not that", "no", "don't", "don’t", "cancel", "stop", "abort"] {
            #expect(parse(phrase) == nil)
            #expect(parse("Actually, \(phrase)", replacing: .type("sample")) == nil)
            #expect(parse("Actually, \(phrase)", replacing: .click("Blue")) == nil)
            #expect(parse("click \(phrase)") == nil)
            #expect(parse("type \(phrase)") == nil)
        }
    }

    @Test func rejectsMixedUnaddressedAndConsequentialRequests() {
        for phrase in [
            "", "click", "click the.", "type", "type   ", "type \"\"", "click \"Search", "clicking Search",
            "Freefall, click Green", "right click Search", "please click Search", "double click Search",
            "click Green and Blue", "click Green or Blue", "click Search, Green", "click Search again",
            "click Search then type something", "type hello and press Return", "click Search. Type words.",
            "type hi; click search", "type hello and send", "type foo then bar", "type hi and hit Enter",
            "click Delete", "click Allow", "click Pay", "click Submit", "click Buy now", "click Install",
            "type my password", "type a token", "type PIN 1234", "type 123 456", "type my api key",
            "type sudo something", "type command V", "type open Terminal", "type I wouldn’t do that",
            "type new line", "type line break", "click never mind", "type <return>", "click Ｃｏｎｆｉｒｍ"
        ] {
            #expect(parse(phrase) == nil)
        }
    }

    @Test func deniesControlsAndDisplayTricksBeforeTrimming() {
        for unsafe in ["\n", "\r", "\t", "\u{0}", "\u{1b}", "\u{7f}", "\u{00ad}", "\u{200b}",
                       "\u{200d}", "\u{2028}", "\u{2029}", "\u{202e}", "\u{2066}", "\u{2069}",
                       "\u{feff}", "\u{034f}", "\u{0336}", "\u{3164}"] {
            #expect(parse("type x\(unsafe)") == nil)
            #expect(parse("click Gr\(unsafe)een") == nil)
            #expect(parse("Actually, a\(unsafe)b", replacing: .type("text")) == nil)
        }
    }

    @Test func rejectsOverlongRequestsInsteadOfTruncating() {
        let label = String(repeating: "X", count: 80)
        let text = String(repeating: "á", count: 160)
        #expect(parse("click \(label)") == .click(label))
        #expect(parse("click \(label)x") == nil)
        #expect(parse("type \(text)") == .type(text))
        #expect(parse("type \(text)x") == nil)
    }
}
