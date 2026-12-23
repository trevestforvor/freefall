import Foundation
import FreefallClient

/// Only a successful operation becomes history. Never include old screenshots,
/// rejected proposals, editor values or earlier dictation in a later observation.
struct GoalStep: Encodable, Equatable, Sendable {
    let action: String
    let label: String
}

struct GoalRequest: Encodable, Sendable {
    let task: String
    let width, height: Int
    let jpeg: Data
    let controls: [GoalControl]
    let history: [GoalStep]
}

struct GoalReply: Decodable, Sendable {
    var action: String?
    var id: Int?
    var text: String?
    var error: String?
}

enum GoalFailure: LocalizedError {
    case unsafe, unsupported, invalid, repeated, limit, timeout, offline, unavailable
    var errorDescription: String? {
        switch self {
        case .unsafe: return "Goal declined. Avoid sensitive data and consequential actions."
        case .unsupported: return "Glimmer could not find a supported next step in this window."
        case .invalid: return "Glimmer did not return a usable step. Check the window and ask again."
        case .repeated: return "Stopped because Glimmer proposed a repeated step."
        case .limit: return "Reached the five-step limit. Check the window before asking again."
        case .timeout: return "Glimmer timed out. Check the window and start a new request."
        case .offline: return "Cannot reach Glimmer on Olares. Check the connection and ask again."
        case .unavailable: return "Check the Olares profile and access to Glimmer."
        }
    }

    init(_ error: String) {
        switch error {
        case "config", "auth": self = .unavailable
        case "private", "unsafe": self = .unsafe
        case "timeout": self = .timeout
        case "offline", "provider": self = .offline
        default: self = .invalid
        }
    }
}

/// One short-lived user request. The worker can propose one native control
/// from this observation. It cannot supply coordinates, a second command or
/// an alternative string to type. Local validation is independent of the model.
struct GlimmerGoal {
    struct Proposal {
        let intent: ScopedIntent
        let control: GoalControl
        let step: GoalStep
    }

    static let limit = 5
    let task: String
    private(set) var history: [GoalStep] = []

    init?(_ text: String, correction: Bool) {
        guard text.utf8.count <= 1200, text.count <= 300,
              !text.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || $0.properties.isDefaultIgnorableCodePoint
              }) else { return nil }
        var request = text.trimmingCharacters(in: .whitespaces)
        if correction {
            guard let prefix = request.range(of: #"(?i)^actually[ ,.:!?–—-]+"#, options: .regularExpression)
            else { return nil }
            request.removeSubrange(prefix)
        }
        let words = request.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let denied: Set<String> = [
            "yes", "approve", "confirm", "cancel", "stop", "repeat", "again", "ignore",
            "execute", "run", "script", "terminal", "shell", "install", "unlock", "authenticate",
            "delete", "erase", "remove", "trash", "discard", "replace", "overwrite", "publish",
            "send", "share", "upload", "submit", "transfer", "pay", "buy", "purchase", "subscribe",
            "password", "passcode", "passphrase", "passkey", "credential", "credentials",
            "secret", "token", "pin", "otp", "cvv", "ssn", "bank", "sudo", "verification"
        ]
        guard !words.isEmpty, denied.isDisjoint(with: words), request.filter(\.isNumber).count < 4,
              !request.contains("://"), !request.contains("@") else { return nil }
        task = request
    }

    private func valid(_ controls: [GoalControl]) -> Bool {
        controls.count <= 24 && Set(controls.map(\.label)).count == controls.count &&
        controls.filter(\.focused).count <= 1 &&
        controls.enumerated().allSatisfy { index, control in
            control.id == index + 1 && control.label == control.label.lowercased() &&
            (control.label.hasSuffix(" field") || (control.label.hasSuffix(" button") && !control.empty)) &&
            HandsFreeActionBackend.supportsAutomatic(.click(control.label))
        }
    }

    func request(_ frame: CapturedFrame, controls: [GoalControl]) throws -> GoalRequest {
        guard frame.cropped, frame.windows == 1, !frame.jpeg.isEmpty, valid(controls),
              controls.allSatisfy({ (0..<frame.width).contains($0.x) && (0..<frame.height).contains($0.y) })
        else { throw GoalFailure.invalid }
        return GoalRequest(task: task, width: frame.width, height: frame.height,
                           jpeg: frame.jpeg, controls: controls, history: history)
    }

    func decide(_ reply: GoalReply, controls: [GoalControl]) throws -> Proposal? {
        guard valid(controls) else { throw GoalFailure.invalid }
        if let error = reply.error { throw GoalFailure(error) }
        if reply.action == "blocked" { throw GoalFailure.unsupported }
        if reply.action == "done", reply.id == nil, reply.text == nil { return nil }
        guard history.count < Self.limit else { throw GoalFailure.limit }
        guard let verb = reply.action, let id = reply.id,
              let control = controls.first(where: { $0.id == id }) else { throw GoalFailure.invalid }
        let step = GoalStep(action: verb, label: control.label)
        guard !history.contains(step) else { throw GoalFailure.repeated }

        let intent: ScopedIntent
        switch verb {
        case "click":
            guard reply.text == nil, !(control.focused && control.label.hasSuffix(" field")) else {
                throw GoalFailure.invalid
            }
            if Self.queryFields.contains(control.label) && (!control.empty || !matchesCue(for: control.label)) {
                throw GoalFailure.unsafe
            }
            // A model may not submit an existing, unrelated query on screen.
            if ["search button", "find button"].contains(control.label) {
                let field = control.label.replacingOccurrences(of: " button", with: " field")
                guard history.last == GoalStep(action: "type", label: field),
                      controls.contains(where: { $0.label == field && $0.focused && !$0.empty }) else {
                    throw GoalFailure.unsafe
                }
            }
            intent = .click(control.label)
        case "type":
            guard control.label.hasSuffix(" field"), control.focused, control.empty,
                  !history.contains(where: { $0.action == "type" }),
                  history.isEmpty || history.last == GoalStep(action: "click", label: control.label),
                  let literal = reply.text, permitsInsertion(literal, into: control.label) else {
                throw GoalFailure.unsafe
            }
            intent = .type(literal)
        default: throw GoalFailure.invalid
        }
        guard HandsFreeActionBackend.supportsAutomatic(intent) else { throw GoalFailure.unsafe }
        return Proposal(intent: intent, control: control, step: step)
    }

    private func permitsInsertion(_ literal: String, into label: String) -> Bool {
        guard (1...120).contains(literal.count), literal == literal.trimmingCharacters(in: .whitespaces),
              ActionVoice.parse("type “\(literal)”", correction: false, previous: nil) == .type(literal)
        else { return false }
        let escaped = NSRegularExpression.escapedPattern(for: literal)
        guard task.range(of: #"(?<![\p{L}\p{N}])"# + escaped + #"(?![\p{L}\p{N}])"#,
                         options: .regularExpression) != nil else { return false }
        return matchesCue(for: label)
    }

    private static let queryFields = ["search field", "find field", "filter field"]

    private func matchesCue(for label: String) -> Bool {
        let cue = Self.queryFields.contains(label) ? #"\b(search|find|filter|results|look up|look for|show me|locate)\b"# :
            #"\b(type|write|insert|fill|put|enter|set|name|title)\b"#
        return task.range(of: cue, options: [.regularExpression, .caseInsensitive]) != nil
    }

    mutating func record(_ proposal: Proposal) {
        history.append(proposal.step)
    }
}
