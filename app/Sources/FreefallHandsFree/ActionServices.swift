import Foundation
import FreefallClient

/// Only the native resolver can construct the production commit closure.
/// The planner has no execution path outside this resolver and the local gate.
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
    let goalControl: GoalControl?
}

@MainActor struct ActionServices {
    typealias Resolve = @MainActor (ScopedIntent, GuideTarget, HandsFreeGuideCapture, CapturedFrame, ActionResolution) async throws -> ResolvedAction
    var resolve: Resolve
    var allows: @MainActor (ActionGateRequest) async -> Bool
    var locate: @MainActor (GuideRequest) async -> GuideReply

    var preflight: @MainActor ([ScopedIntent]) async -> Bool = { _ in false }

    var discover: @MainActor (GuideTarget, HandsFreeGuideCapture, CapturedFrame) async throws -> [GoalControl] = {
        _, _, _ in throw GoalFailure.unsupported
    }
    var newWebSession: () -> WebGoalSession = { WebGoalSession() }
    var discoverPage: @MainActor (GuideTarget, HandsFreeGuideCapture, CapturedFrame, WebGoalPage) async throws -> [GoalControl] = {
        _, _, _, _ in throw GoalFailure.unsupported
    }
    var plan: @MainActor (GoalRequest) async -> GoalReply = { _ in GoalReply(error: "config") }

    static func local(checkout: URL? = nil) -> Self {
        let backend = HandsFreeActionBackend()
        return Self(resolve: { intent, target, capture, frame, context in
            let plan = try await backend.prepare(intent, target: target, capture: capture, frame: frame,
                hint: context.hint, automatic: context.automatic, after: context.after, requireEmpty: context.requireEmpty,
                goalControl: context.goalControl)
            return ResolvedAction(point: plan.point, label: plan.label, nativePlan: plan) { valid, progress in
                backend.progress = { count in progress(count) }
                defer { backend.progress = nil }
                return try await backend.perform(plan, shouldContinue: valid)
            }
        }, allows: { await GuideWorker(root: checkout).allowsReview($0) },
           locate: { await GuideWorker(root: checkout).run($0) },
           preflight: { await GuideWorker(root: checkout).preflight($0) },
           discover: { try await backend.goalControls(target: $0, capture: $1, frame: $2) },
           discoverPage: { try await backend.goalControls(target: $0, capture: $1, frame: $2, page: $3) },
           plan: { await GuideWorker(root: checkout).plan($0) })
    }

    func prepare(_ intent: ScopedIntent, target: GuideTarget, capture: HandsFreeGuideCapture,
                 frame: CapturedFrame, automatic: Bool = false, after: PreparedAction? = nil,
                 requireEmpty: Bool = false, goalControl: GoalControl? = nil) async throws -> ResolvedAction {
        guard HandsFreeActionBackend.supports(target), capture.isCurrent(target, frame: frame) else {
            throw ActionFailure.changed
        }
        guard goalControl == nil || (automatic && HandsFreeActionBackend.supportsAutomaticTarget(target)) else {
            throw ActionFailure.denied
        }
        // Navigation is only available in a browser Goal with a fresh
        // frame-local choice. Reviewed or scripted actions have no such grant.
        if intent.isWebNavigation {
            guard automatic, target.usesWebGoals, let goalControl else { throw ActionFailure.denied }
            switch intent {
            case .scroll(let direction) where goalControl.label == direction.label: break
            case .click(let name) where goalControl.label == name: break
            default: throw ActionFailure.denied
            }
        }
        var hint: CGPoint?
        if automatic {
            guard HandsFreeActionBackend.supportsAutomatic(intent), intent.visualQuery == nil else {
                throw ActionFailure.denied
            }
        } else if case .click = intent, let description = intent.visualQuery {
            // Reviewed Actions share only the closed vocabulary of visual descriptors.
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
        let context = ActionResolution(hint: hint, automatic: automatic, after: after, requireEmpty: requireEmpty,
                                       goalControl: goalControl)
        let action = try await resolve(intent, target, capture, meta, context)
        try Task.checkCancellation()
        guard let gate = ActionGateRequest(intent, label: action.label, point: action.point, frame: meta),
              await allows(gate) else { throw ActionFailure.denied }
        try Task.checkCancellation()
        return action
    }
}
