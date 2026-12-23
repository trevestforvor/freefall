import AppKit
import Combine
import CoreMedia
import FreefallCore
import ImageIO
import ScreenCaptureKit

/// A selection names a particular launch, even if macOS later reuses its PID.
public struct GuideTarget: Identifiable, Hashable, Sendable {
    let identity: ProcessIdentity
    public var id: pid_t { identity.pid }
    public let name: String
    public let bundleID: String

    var allowed: Bool {
        id > 0 && id != getpid() && !name.isEmpty && !bundleID.isEmpty && bundleID != Bundle.main.bundleIdentifier &&
        !PasswordManagers.matches(bundleID: bundleID, appName: name, title: nil)
    }
}

enum GuideCaptureError: LocalizedError {
    case permissions, changed, timeout, empty, protectedField
    var errorDescription: String? {
        switch self {
        case .permissions: return "Allow Screen Recording and Accessibility for HandsFree, then try again."
        case .changed: return "Bring the selected app to the front and keep its window in place. Select it again if it reopened."
        case .timeout: return "Capture timed out. Keep the selected window visible and ask again."
        case .empty: return "No usable picture. Try a visible window that allows screen sharing."
        case .protectedField: return "Couldn’t safely hide password fields. Move focus away from sensitive information and try again."
        }
    }
}

/// Only the front normal window of the selected process is eligible. No titles,
/// Accessibility values, or other documents in the same app are needed.
struct GuideWindow: Equatable, Sendable {
    let number: CGWindowID
    let bounds: CGRect
    let display: DisplayGeometry

    var area: DisplayGeometry? {
        CaptureSource.cropRegion(windows: [(bounds.minX, bounds.minY, bounds.width, bounds.height)], display: display)
    }

    static func visible(_ row: [String: Any], displays: [DisplayGeometry]) -> GuideWindow? {
        guard row[kCGWindowLayer as String] as? Int == 0,
              row[kCGWindowIsOnscreen as String] as? Bool == true,
              let alpha = row[kCGWindowAlpha as String] as? Double, alpha > 0,
              let number = row[kCGWindowNumber as String] as? CGWindowID, number != 0,
              let b = row[kCGWindowBounds as String] as? NSDictionary,
              let r = CGRect(dictionaryRepresentation: b as CFDictionary),
              r.width >= 16, r.height >= 16, !r.isInfinite,
              let display = displays.first(where: { $0.contains(r.midX, r.midY) })
        else { return nil }
        return GuideWindow(number: number, bounds: r, display: display)
    }
}

@MainActor public final class HandsFreeGuideCapture {
    private let window: (GuideTarget) -> GuideWindow?
    private let read: (GuideTarget, GuideWindow) async throws -> CapturedFrame
    private let timeout: UInt64
    private var observing = Set<AnyCancellable>()
    private var sequence: UInt32 = 0
    private var pending: AsyncThrowingStream<CapturedFrame, Error>.Continuation?
    private var reader: Task<Void, Never>?
    private var last: (target: GuideTarget, window: GuideWindow)?

    public convenience init() {
        self.init(window: Self.currentWindow, read: Self.takePicture)
        // Invalidate even if the user switches away and back while the model
        // is answering. No image is retained to do this check.
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didDeactivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification,
                     NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.willSleepNotification] {
            center.publisher(for: name).receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.invalidate(GuideCaptureError.changed) }.store(in: &observing)
        }
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.invalidate(GuideCaptureError.changed) }.store(in: &observing)
    }

    // Tests inject both window metadata and the one-frame source.
    init(timeout: UInt64 = 5_000_000_000, window: @escaping (GuideTarget) -> GuideWindow?,
         read: @escaping (GuideTarget, GuideWindow) async throws -> CapturedFrame) {
        self.timeout = timeout
        self.window = window
        self.read = read
    }

    private static func target(_ app: NSRunningApplication) -> GuideTarget? {
        guard app.activationPolicy == .regular, !app.isHidden, !app.isTerminated,
              let bundleID = app.bundleIdentifier, let name = app.localizedName,
              let identity = ProcessIdentity.of(app.processIdentifier) else { return nil }
        let t = GuideTarget(identity: identity, name: name, bundleID: bundleID)
        return t.allowed ? t : nil
    }

    private static func windows() -> [(pid_t, GuideWindow)] {
        let displays = Displays.all()
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        return (list as? [[String: Any]] ?? []).compactMap { row in
            guard let pid = row[kCGWindowOwnerPID as String] as? pid_t,
                  let window = GuideWindow.visible(row, displays: displays) else { return nil }
            return (pid, window)
        }
    }

    public static func availableTargets() -> [GuideTarget] {
        let visible = Set(windows().map { $0.0 })
        return NSWorkspace.shared.runningApplications.filter { visible.contains($0.processIdentifier) }
            .compactMap(target).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func currentWindow(_ selected: GuideTarget) -> GuideWindow? {
        guard let front = NSWorkspace.shared.frontmostApplication, target(front) == selected,
              let (pid, window) = windows().first, pid == selected.id else { return nil }
        return window
    }

    public func isFrontmost(_ target: GuideTarget) -> Bool { target.allowed && window(target) != nil }

    public func currentWindowID(_ target: GuideTarget) -> CGWindowID? {
        target.allowed ? window(target)?.number : nil
    }

    func actionWindow(_ target: GuideTarget, frame: CapturedFrame) -> GuideWindow? {
        isCurrent(target, frame: frame) ? last?.window : nil
    }

    public func isCurrent(_ target: GuideTarget, frame: CapturedFrame) -> Bool {
        guard let last, last.target == target, sequence == frame.seq, last.window.area == frame.display else { return false }
        guard window(target) == last.window else { cancel(); return false }
        return true
    }

    public func cancel() { invalidate(CancellationError()) }

    private func invalidate(_ error: Error) {
        sequence &+= 1
        last = nil
        reader?.cancel()
        reader = nil
        pending?.finish(throwing: error)
        pending = nil
    }

    public func capture(_ target: GuideTarget) async throws -> CapturedFrame {
        try Task.checkCancellation()
        cancel()
        let token = sequence
        guard target.allowed, let start = window(target) else { throw GuideCaptureError.changed }
        // A stalled ScreenCaptureKit callback must not delay Stop or a later
        // request. Only this stream can publish to this invocation.
        let (frames, sink) = AsyncThrowingStream<CapturedFrame, Error>.makeStream()
        pending = sink
        let worker = Task { [read] in
            do {
                try Task.checkCancellation()
                let picture = try await read(target, start)
                try Task.checkCancellation()
                sink.yield(picture)
                sink.finish()
            } catch let error as GuideCaptureError { sink.finish(throwing: error) }
            catch { sink.finish(throwing: GuideCaptureError.empty) }
        }
        reader = worker
        let timer = Task { [timeout] in
            try await Task.sleep(nanoseconds: timeout)
            sink.finish(throwing: GuideCaptureError.timeout)
            worker.cancel()
        }
        defer {
            timer.cancel()
            worker.cancel()
            if sequence == token { pending = nil; reader = nil }
        }
        for try await var frame in frames {
            try Task.checkCancellation()
            guard token == sequence, window(target) == start else { throw GuideCaptureError.changed }
            guard frame.display == start.area, Self.usable(frame) else { throw GuideCaptureError.empty }
            frame.seq = token
            last = (target, start)
            return frame
        }
        throw CancellationError()
    }

    static func usable(_ frame: CapturedFrame) -> Bool {
        guard frame.windows == 1, frame.captured != nil, frame.jpeg.count <= 2_900_000,
              (16...1280).contains(frame.width), (16...1280).contains(frame.height),
              frame.jpeg.starts(with: [0xff, 0xd8]),
              let source = CGImageSourceCreateWithData(frame.jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == frame.width, image.height == frame.height else { return false }
        // Reject blank, fully redacted and flat placeholder images. Ignore the
        // black outer mask so its border cannot make a flat image look valid.
        var pixels = [UInt8](repeating: 0, count: 64 * 64)
        return pixels.withUnsafeMutableBytes { bytes in
            guard let ctx = CGContext(data: bytes.baseAddress, width: 64, height: 64, bitsPerComponent: 8,
                                      bytesPerRow: 64, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 64))
            let center = (4..<60).flatMap { y in bytes[(y * 64 + 4)..<(y * 64 + 60)] }
            return (center.max() ?? 0) - (center.min() ?? 0) >= 8
        }
    }

    private static func takePicture(_ target: GuideTarget, window: GuideWindow) async throws -> CapturedFrame {
        guard ScreenCapturer.hasPermission, AXIsProcessTrusted() else { throw GuideCaptureError.permissions }
        let before = try await SingleFrame.preflight(target)
        try Task.checkCancellation()
        guard currentWindow(target) == window else { throw GuideCaptureError.changed }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        guard currentWindow(target) == window, let area = window.area,
              let screen = content.displays.first(where: { $0.displayID == window.display.id }),
              let selected = content.windows.first(where: { $0.windowID == window.number }),
              selected.owningApplication?.processID == target.id,
              selected.owningApplication?.bundleIdentifier == target.bundleID,
              selected.windowLayer == 0, selected.isOnScreen, selected.frame == window.bounds
        else { throw GuideCaptureError.changed }

        var options = CaptureOptions()
        options.mode = .app
        options.targetApp = String(target.id)
        options.displayID = window.display.id
        options.maxEdge = 1280
        options.hidePasswordManagers = true
        options.includeOwnWindows = false
        let clock = SessionClock()
        let output = SingleFrame()
        let source = ScreenCapturer(options: options, clock: clock) { output.frame = $0 }
        source.bound = target.identity
        source.display = area
        source.lastPasswordManagerWindows = source.passwordManagerWindows()
        source.appWindows = { pid in
            guard pid == target.id else { return [] }
            let r = window.bounds
            return [(r.minX, r.minY, r.width, r.height)]
        }
        // Use ScreenCapturer's private encoding path, with an even narrower
        // inclusion filter. No stream, display fallback, watchdog or replay.
        let filter = SCContentFilter(display: screen, including: [selected])
        let config = source.configuration(for: area, full: window.display)
        if #available(macOS 14.2, *) {
            filter.includeMenuBar = false
            config.includeChildWindows = false
        }
        config.showsCursor = false
        try Task.checkCancellation()
        let taken = clock.now()
        let sample = try await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config)
        try Task.checkCancellation()
        guard currentWindow(target) == window else { throw GuideCaptureError.changed }
        guard sample.isValid, CMSampleBufferDataIsReady(sample), let buffer = sample.imageBuffer,
              source.geometry(of: buffer, displayTime: nil) == area else { throw GuideCaptureError.empty }
        let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first
        if let status = info?[.status] as? Int, SCFrameStatus(rawValue: status) != .complete {
            throw GuideCaptureError.empty
        }
        let frame = try await output.encode(buffer, with: source, area: area, taken: taken, before: before)
        guard ScreenCapturer.hasPermission, AXIsProcessTrusted() else { throw GuideCaptureError.permissions }
        return frame
    }
}

// The capture source and buffer are handed off once. Only the encoder reads
// and writes the callback result. No AX work or JPEG encoding on the UI actor.
final class SingleFrame {
    var frame: CapturedFrame?
    private static let queue = DispatchQueue(label: "freefall.guide.single-frame")

    // With no prior frame, wait for the private scan to populate its cache.
    // Keep both focused-field rectangles even if the focus moves during it.
    static func fields(_ mask: SecureFieldMask, pid: pid_t) -> SecureFieldMask.Verdict {
        mask.background = { $0() }
        let first = mask.verdict(.app(pid))
        switch first {
        case .hold(.webFieldUnknown): return mask.verdict(.app(pid))
        case .hold: return first
        case .mask(let fields):
            let refreshed = mask.verdict(.app(pid))
            if case .mask(let other) = refreshed { return .mask(fields + other) }
            return refreshed
        }
    }

    static func preflight(_ target: GuideTarget) async throws -> [CGRect] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard ProcessIdentity.of(target.id) == target.identity else {
                    continuation.resume(throwing: GuideCaptureError.changed)
                    return
                }
                let result = fields(SecureFieldMask(), pid: target.id)
                // Restore the browser's AX flag even if the screenshot stalls.
                SecureFieldMask.restoreManualAccessibility()
                if case .mask(let fields) = result { continuation.resume(returning: fields) }
                else { continuation.resume(throwing: GuideCaptureError.protectedField) }
            }
        }
    }

    func encode(_ buffer: CVPixelBuffer, with source: ScreenCapturer, area: DisplayGeometry, taken: Double,
                before: [CGRect]) async throws -> CapturedFrame {
        return try await withCheckedThrowingContinuation { continuation in
            Self.queue.async(execute: DispatchWorkItem { [self] in
                source.secureFields = { scope in
                    guard case .app(let pid) = scope else { return .hold(.focusedUnknown) }
                    let result = Self.fields(SecureFieldMask(), pid: pid)
                    if case .mask(let after) = result { return .mask(before + after) }
                    return result
                }
                source.emit(buffer, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
                            changed: nil, area: area, captured: taken)
                SecureFieldMask.restoreManualAccessibility()
                if let frame { continuation.resume(returning: frame) }
                else { continuation.resume(throwing: GuideCaptureError.protectedField) }
            })
        }
    }
}
