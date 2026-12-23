import Foundation
import FreefallClient

/// Only the native resolver can construct the production commit closure.
/// A model may indicate a location. It cannot choose a verb or produce text to insert.
struct ResolvedAction {
    typealias Valid = @MainActor () -> Bool
    typealias Progress = @MainActor (Int) -> Void
    typealias Commit = @MainActor (@escaping Valid, @escaping Progress) async throws -> Int
    let point: CGPoint
    let label: String
    var nativePlan: PreparedAction? = nil
    let commit: Commit
}

enum ActionFailure: LocalizedError {
    case missing, denied, changed, expired, unavailable
    var errorDescription: String? {
        switch self {
        case .missing: return "No clear visual match. Try the exact name of the control."
        case .denied: return "The local safety check declined this action."
        case .changed: return "The selected window changed. Ask again."
        case .expired: return "Approval expired. Ask again."
        case .unavailable: return "The input monitor is unavailable. Check Accessibility and Input Monitoring."
        }
    }
}

/// Only reviewed requests may use a visual hint. Automatic steps bind
/// their target to the last successful native operation in this turn.
struct ActionResolution {
    let hint: CGPoint?
    let automatic: Bool
    let after: PreparedAction?
    let requireEmpty: Bool
}

@MainActor struct ActionServices {
    typealias Resolve = @MainActor (ScopedIntent, GuideTarget, HandsFreeGuideCapture, CapturedFrame, ActionResolution) async throws -> ResolvedAction
    var resolve: Resolve
    var allows: @MainActor (ActionGateRequest) async -> Bool
    var locate: @MainActor (GuideRequest) async -> GuideReply

    var preflight: @MainActor ([ScopedIntent]) async -> Bool = { _ in false }

    static func local(checkout: URL? = nil) -> Self {
        let backend = HandsFreeActionBackend()
        return Self(resolve: { intent, target, capture, frame, context in
            let plan = try await backend.prepare(intent, target: target, capture: capture, frame: frame,
                hint: context.hint, automatic: context.automatic, after: context.after, requireEmpty: context.requireEmpty)
            return ResolvedAction(point: plan.point, label: plan.label, nativePlan: plan) { valid, progress in
                backend.progress = { count in progress(count) }
                defer { backend.progress = nil }
                return try await backend.perform(plan, shouldContinue: valid)
            }
        }, allows: { await GuideWorker(root: checkout).allowsReview($0) },
           locate: { await GuideWorker(root: checkout).run($0) },
           preflight: { await GuideWorker(root: checkout).preflight($0) })
    }

    func prepare(_ intent: ScopedIntent, target: GuideTarget, capture: HandsFreeGuideCapture,
                 frame: CapturedFrame, automatic: Bool = false, after: PreparedAction? = nil,
                 requireEmpty: Bool = false) async throws -> ResolvedAction {
        guard HandsFreeActionBackend.supports(target), capture.isCurrent(target, frame: frame) else {
            throw ActionFailure.changed
        }
        var hint: CGPoint?
        if automatic {
            guard HandsFreeActionBackend.supportsAutomatic(intent), intent.visualQuery == nil else {
                throw ActionFailure.denied
            }
        } else if case .click = intent, let description = intent.visualQuery {
            // Only the closed vocabulary of visual descriptors can reach Olares.
            // Never forward a dictation or prior transcript in Actions mode.
            let request = GuideRequest("Point to the \(description).", previous: nil, frame: frame)
            let reply = await locate(request)
            try Task.checkCancellation()
            guard reply.error == nil, let x = reply.x, let y = reply.y,
                  (0..<frame.width).contains(x), (0..<frame.height).contains(y) else { throw ActionFailure.missing }
            let point = frame.mapping.toGlobal(Double(x), Double(y))
            hint = CGPoint(x: point.x, y: point.y)
        }
        try Task.checkCancellation()
        guard capture.isCurrent(target, frame: frame) else { throw ActionFailure.changed }
        var meta = frame
        meta.jpeg = Data()
        let context = ActionResolution(hint: hint, automatic: automatic, after: after, requireEmpty: requireEmpty)
        let action = try await resolve(intent, target, capture, meta, context)
        try Task.checkCancellation()
        guard let gate = ActionGateRequest(intent, label: action.label, point: action.point, frame: meta),
              await allows(gate) else { throw ActionFailure.denied }
        try Task.checkCancellation()
        return action
    }
}
