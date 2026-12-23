import Foundation
import FreefallClient

/// Parse the final local transcript only. A proposal is never an approval.
/// SpokenIntent has already checked and removed the address phrase.
enum ActionVoice {
    private enum Verb: String { case click, type }

    static func parse(_ text: String, correction: Bool, previous: ScopedIntent?) -> ScopedIntent? {
        guard text.utf8.count <= 1_024, printable(text) else { return nil }
        var request = text.trimmingCharacters(in: .whitespaces)
        if correction {
            guard previous != nil, let corrected = removing("actually", from: request) else { return nil }
            request = corrected
        }

        let verb: Verb
        let implicit: Bool
        if let target = removing("click", from: request) {
            verb = .click
            request = target
            implicit = false
        } else if let literal = removing("type", from: request) {
            verb = .type
            request = literal
            implicit = false
        } else {
            // An unaddressed correction may replace the pending object's
            // label or literal. Never prepend or append the previous text.
            guard correction, let previous else { return nil }
            switch previous {
            case .click: verb = .click
            case .type: verb = .type
            case .scroll: return nil
            }
            implicit = true
        }

        if verb == .click {
            request = removing("on", from: request) ?? request
            request = removing("the", from: request) ?? request
        }
        // Phonon normally supplies a sentence-ending period. Explicitly
        // quoted content preserves its own punctuation, including a period.
        if (request.hasSuffix(".") && !request.hasSuffix("..")) ||
            (verb == .click && (request.hasSuffix("!") || request.hasSuffix("?"))) {
            request.removeLast()
        }
        if implicit, verb == .click, request.lowercased().hasSuffix(" one") {
            request.removeLast(4)
        }
        guard let value = unquote(request.trimmingCharacters(in: .whitespaces)),
              !value.isEmpty, value.count <= (verb == .click ? 80 : 160),
              safe(value, verb: verb) else { return nil }
        return verb == .click ? .click(value) : .type(value)
    }

    private static func removing(_ word: String, from text: String) -> String? {
        let prefix = text.prefix(word.count)
        guard prefix.lowercased() == word else { return nil }
        let tail = text.dropFirst(word.count)
        guard let separator = tail.first, separator == " " || separator == "," || separator == ":" ||
              (separator == "." && tail.dropFirst().first == " ") else {
            return nil
        }
        return String(tail.dropFirst().drop(while: { $0 == " " }))
    }

    private static func unquote(_ text: String) -> String? {
        let pairs: [Character: Character] = ["\"": "\"", "“": "”", "'": "'", "‘": "’"]
        if let first = text.first, let expected = pairs[first] {
            guard text.count > 2, text.last == expected else { return nil }
            return String(text.dropFirst().dropLast())
        }
        return text
    }

    /// Check before trimming. Nothing invisible may change the preview or
    /// become an implicit keyboard command. Literal text is never truncated.
    private static func printable(_ text: String) -> Bool {
        let allowed = CharacterSet(charactersIn: " ,.:!?-'‘’“”\"–—()&@%+")
        return text.precomposedStringWithCanonicalMapping.unicodeScalars.allSatisfy { scalar in
            let properties = scalar.properties
            guard !properties.isDefaultIgnorableCodePoint else { return false }
            return properties.isAlphabetic || properties.generalCategory == .decimalNumber ||
                allowed.contains(scalar)
        }
    }

    // This conservative grammar is the first filter. The actual matched
    // element, window, permissions and approval are checked by the executor.
    private static let blocked: Set<String> = [
        "yes", "yep", "yeah", "ok", "okay", "sure", "confirm", "approve", "allow", "accept",
        "proceed", "continue", "authorize", "agree", "grant", "execute", "permission", "consent",
        "no", "not", "never", "dont", "cannot", "cant", "wont", "without", "avoid", "ignore", "except",
        "actually", "instead", "then", "afterwards", "also", "followed", "freefall",
        "stop", "cancel", "abort", "wait", "undo", "redo", "again", "repeat", "once", "twice",
        "click", "tap", "type", "press", "paste", "copy", "write", "enter", "return", "submit",
        "escape", "shift", "command", "control", "hotkey", "shortcut", "backspace",
        "scroll", "drag", "select", "open", "close", "quit", "run", "launch", "install",
        "delete", "erase", "discard", "remove", "trash", "save", "replace", "reset", "clear",
        "send", "share", "post", "publish", "upload", "invite", "buy", "order", "pay", "purchase",
        "checkout", "transfer", "subscribe", "unlock", "login", "logout", "sign", "authenticate",
        "password", "passcode", "passphrase", "credentials", "credential", "passkey", "secret",
        "apikey", "token", "key", "otp", "pin", "code", "cvv", "cvc", "ssn", "card", "bank",
        "bearer", "verification", "keychain", "recovery", "seed", "2fa", "mfa",
        "sudo", "terminal", "shell", "javascript", "script", "applescript", "osascript"
    ]

    private static func safe(_ text: String, verb: Verb) -> Bool {
        let folded = text.precomposedStringWithCompatibilityMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "’", with: "'")
        let words = folded.replacingOccurrences(of: "'", with: "")
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
        guard let first = words.first, !words.contains(where: blocked.contains),
              !folded.contains("n't"), !text.contains("&&"),
              text.filter(\.isNumber).count < 4 else { return false }
        if verb == .click {
            guard !words.contains("and"), !words.contains("or"), !text.contains(",") else { return false }
            if words.count == 1 && ["the", "a", "on", "it", "one", "that", "this"].contains(first) {
                return false
            }
        } else if words == ["tab"] {
            return false
        }
        let phrase = " " + words.joined(separator: " ") + " "
        let restricted = ["go ahead", "do it", "sign in", "log in", "new line", "line break",
                          "one time", "credit card", "pass word", "private key", "api key"]
        return !restricted.contains { phrase.contains(" \($0) ") }
    }
}
