import AppKit
import FreefallClient
import SwiftUI

struct ActionPreview {
    let id: UUID
    let app: String
    let label: String
    let intent: ScopedIntent
    let point: CGPoint
    let expires: ContinuousClock.Instant
    let alreadyInserted: Int
    var isTyping: Bool { if case .type = intent { return true }; return false }
}

/// An approval belongs to one proposal. Dismissal never accepts it.
@MainActor protocol ActionReviewing: AnyObject {
    func show(_ preview: ActionPreview, reply: @escaping @MainActor (Bool) -> Void)
    func contains(_ point: CGPoint) -> Bool
    func dismiss()
}

/// Keep the selected application frontmost, including when the user approves.
@MainActor private final class ReviewPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func sendEvent(_ event: NSEvent) {
        if InjectedInput.isOurs(event.cgEvent) { return }
        super.sendEvent(event)
    }
}

/// No default action, keyboard shortcut, AXPress or speech path. Require a
/// fresh left-button press and release in the same visible approval button.
@MainActor private final class PhysicalButton: NSButton {
    var approve: (() -> Void)?
    private var down: TimeInterval?
    private let created = ProcessInfo.processInfo.systemUptime
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { false }

    private func valid(_ event: NSEvent) -> Bool {
        guard let cg = event.cgEvent, let window, event.window === window, window.isVisible,
              !InjectedInput.isOurs(cg), !InjectedInput.shared.posting,
              event.timestamp > created + 0.35, event.clickCount == 1,
              event.modifierFlags.intersection([.shift, .command, .control, .option]).isEmpty,
              bounds.contains(convert(event.locationInWindow, from: nil)) else { return false }
        return true
    }

    override func mouseDown(with event: NSEvent) {
        down = valid(event) ? event.timestamp : nil
        highlight(down != nil)
    }

    override func mouseUp(with event: NSEvent) {
        defer { down = nil; highlight(false) }
        guard let down, event.timestamp >= down, event.timestamp - down < 3, valid(event) else { return }
        approve?()
    }
}

private struct ReviewButton: NSViewRepresentable {
    let title: String
    let approve: () -> Void
    func makeNSView(context: Context) -> PhysicalButton {
        let button = PhysicalButton()
        button.title = title
        button.bezelStyle = .rounded
        button.controlSize = .large
        button.setButtonType(.momentaryPushIn)
        button.bezelColor = .controlAccentColor
        button.approve = approve
        return button
    }
    func updateNSView(_ button: PhysicalButton, context: Context) {}
}

private struct ActionCard: View {
    let preview: ActionPreview
    let reply: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Image(systemName: preview.isTyping ? "keyboard" : "cursorarrow.click")
                    .font(.title3).foregroundStyle(.tint)
                Text(preview.isTyping ? "Insert text" : "Click once").font(.title3.bold())
                Spacer()
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let seconds = max(0, (preview.expires - ContinuousClock.now).components.seconds + 1)
                    Text("\(seconds)s").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            Text(verbatim: "\(preview.app)  ›  \(preview.label)")
                .font(.body.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
            if case .type(let literal) = preview.intent {
                Text(verbatim: literal).font(.system(.body, design: .monospaced))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
                if preview.alreadyInserted > 0 {
                    Text("Previously inserted text stays. This adds text at the current cursor.")
                        .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
            Text("Say “Actually…” to correct this, or “Stop” to cancel.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { reply(false) }.controlSize(.large)
                ReviewButton(title: preview.isTyping ? "Insert once" : "Click once") { reply(true) }
                    .fixedSize()
            }
        }
        .padding(19).frame(width: 390)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(.secondary.opacity(0.28)))
    }
}

@MainActor final class ActionReview: ActionReviewing {
    private var panel: ReviewPanel?
    private var id: UUID?

    func show(_ preview: ActionPreview, reply: @escaping @MainActor (Bool) -> Void) {
        dismiss()
        let height = NSScreen.screens.first?.frame.height ?? 0
        let spot = CGPoint(x: preview.point.x, y: height - preview.point.y)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(spot) }) else {
            reply(false)
            return
        }
        id = preview.id
        let card = ActionCard(preview: preview) { [weak self] approved in
            guard let self, self.id == preview.id else { return }
            self.dismiss()
            reply(approved && ContinuousClock.now < preview.expires)
        }
        let view = NSHostingView(rootView: card)
        let size = view.fittingSize
        let visible = screen.visibleFrame.insetBy(dx: 16, dy: 16)
        guard size.width <= visible.width, size.height <= visible.height else { dismiss(); reply(false); return }
        let origin = CGPoint(x: spot.x > visible.midX ? visible.minX : visible.maxX - size.width,
                             y: spot.y > visible.midY ? visible.minY : visible.maxY - size.height)
        let rect = CGRect(origin: origin, size: size)
        guard !rect.insetBy(dx: -10, dy: -10).contains(spot) else { dismiss(); reply(false); return }
        let panel = ReviewPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        panel.sharingType = .none
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.contentView = view
        panel.setFrame(rect, display: true)
        self.panel = panel
        panel.orderFrontRegardless()
    }

    func contains(_ point: CGPoint) -> Bool {
        guard let panel, panel.isVisible, let height = NSScreen.screens.first?.frame.height else { return false }
        return panel.frame.contains(CGPoint(x: point.x, y: height - point.y))
    }

    func dismiss() {
        id = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
    }
}
