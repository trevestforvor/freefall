import AppKit
import FreefallCore

/// Freefall's Guide renderer with a deliberately narrow local entry point.
/// start() would connect a separate websocket and start continuous capture.
/// This client only presents a local typed result for a single private frame.
@MainActor public final class HandsFreeGuide {
    let client: ClientSession

    public init(bundleID: String, overlay: OverlayController?) {
        var config = SessionConfig()
        config.mode = .guide
        config.captureMode = .app
        config.targetApp = bundleID
        config.sendsMicrophone = false
        config.inputTap = false
        config.captureEnabled = false
        client = ClientSession(config: config, overlay: overlay)
    }

    /// Validate the entire response before publishing either part of it.
    @discardableResult
    public func present(x: Int?, y: Int?, answer: String?, mapping: Mapping) -> Bool {
        guard client.config.mode == .guide, client.config.isPrivate, !client.config.driveConsent,
              (x != nil) == (y != nil), x != nil || answer != nil else { return false }
        if let answer {
            guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  answer.count <= 240, answer.rangeOfCharacter(from: .controlCharacters) == nil
            else { return false }
        }
        if let x, let y {
            guard (0..<mapping.shotW).contains(x), (0..<mapping.shotH).contains(y) else { return false }
            let point = Command.pointAt(x: x, y: y, label: "")
            let result = client.executor.execute(point, mapping: mapping)
            guard result.ok, result.via == "overlay", result.planned.isEmpty else { return false }
            client.show(point, mapping: mapping, outcome: result)
        }
        if let answer { client.say(answer) }
        return true
    }

    public func close() {
        clear()
        guard let overlay = client.overlay else { return }
        if let observer = overlay.observer {
            NotificationCenter.default.removeObserver(observer)
            overlay.observer = nil
        }
        overlay.model.onStop = nil
        overlay.hide()
    }

    public func clear() {
        guard let overlay = client.overlay else { return }
        overlay.model.flight = nil
        overlay.model.bubble = nil
        overlay.model.clearInk()
        overlay.drawing.store.clear(byUser: false)
    }
}
