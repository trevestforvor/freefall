import Foundation
import FreefallClient

/// Parse the entire local transcript before offering any step to the executor.
/// A correction can inherit the interrupted verb, never its payload or queue.
enum ActionSequence {
    static let limit = 5
    private static let spaces = CharacterSet(charactersIn: " ")
    // Phonon may put a comma or sentence break on either side of "then".
    // Bare "and type" is allowed only immediately after an explicit field.
    private static let join = #"(?i)(?:[,.] *| +)(?:(?:and +)?then(?:[,.] *| +)|and +(?=type\b))"#

    static func parse(_ text: String, correction: Bool, previous: ScopedIntent?) -> [ScopedIntent]? {
        guard text.utf8.count <= 1_024 else { return nil }
        var rest = text.trimmingCharacters(in: spaces)
        if correction {
            guard previous != nil,
                  let prefix = rest.range(of: #"(?i)^actually(?: +|[,:] *|\. +)"#, options: .regularExpression)
            else { return nil }
            rest.removeSubrange(prefix)
        }

        var steps: [ScopedIntent] = []
        while steps.count < limit {
            let separator = rest.range(of: join, options: .regularExpression)
            if steps.isEmpty, separator != nil {
                // A quoted "then click" could be dictation. Don't turn it into
                // an action. Apostrophes inside words are still ordinary text.
                let quote = #"[“”"‘]|(?<![\p{L}\p{N}])['’]|['’](?![\p{L}\p{N}])"#
                guard rest.range(of: quote, options: .regularExpression) == nil else { return nil }
            }
            let clause = rest[..<(separator?.lowerBound ?? rest.endIndex)].trimmingCharacters(in: spaces)
            guard let intents = parseClause(clause, correction: correction && steps.isEmpty, previous: previous),
                  steps.count + intents.count <= limit else { return nil }
            steps += intents
            guard let separator else { return steps }
            if !rest[separator].lowercased().contains("then") {
                guard case .click(let label) = steps.last, label.lowercased().hasSuffix(" field") else { return nil }
            }
            rest.removeSubrange(..<separator.upperBound)
        }
        return nil
    }

    private static func parseClause(_ clause: String, correction: Bool, previous: ScopedIntent?) -> [ScopedIntent]? {
        guard !clause.isEmpty else { return nil }
        let search = #"(?i)\bsearch +for\b"#
        if let marker = clause.range(of: search, options: .regularExpression) {
            let tail = clause[marker.upperBound...]
            guard marker.lowerBound == clause.startIndex, let first = tail.first, " ,:".contains(first),
                  tail.range(of: search, options: .regularExpression) == nil,
                  let typing = ActionVoice.parse("type" + tail, correction: false, previous: nil)
            else { return nil }
            return [.click("search field"), typing, .click("search button")]
        }
        let command = correction ? "Actually, " + clause : clause
        guard let step = ActionVoice.parse(command, correction: correction, previous: previous) else { return nil }
        return [step]
    }
}
