import AppKit
import Testing
@testable import FreefallClient
import FreefallCore

@MainActor @Suite struct HandsFreeGuideCaptureTests {
    private let target = GuideTarget(identity: ProcessIdentity(pid: 34, startSec: 100, startUsec: 1),
                                     name: "Fixture", bundleID: "example.fixture")
    private let window = GuideWindow(number: 17, bounds: CGRect(x: -120, y: 40, width: 112, height: 112),
        display: DisplayGeometry(id: 2, x: -128, y: 0, widthPt: 128, heightPt: 300, scale: 1))

    private func picture(blank: Bool = false) throws -> CapturedFrame {
        let ctx = try #require(CGContext(data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 128,
                                         space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        ctx.setFillColor(gray: 0.5, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
        if !blank {
            ctx.setFillColor(gray: 0.9, alpha: 1)
            ctx.fill(CGRect(x: 28, y: 32, width: 16, height: 32))
        }
        let image = try #require(ctx.makeImage())
        let jpeg = try #require(ScreenCapturer.jpeg(image, quality: 0.7))
        return CapturedFrame(jpeg: jpeg, seq: 1, ts: 1, width: 128, height: 128,
                             display: try #require(window.area), changedRect: nil, cropped: true, windows: 1, captured: 0.8)
    }

    @Test func refusesHiddenOrOffDisplayWindows() {
        var row: [String: Any] = [kCGWindowNumber as String: window.number, kCGWindowLayer as String: 0,
            kCGWindowIsOnscreen as String: true, kCGWindowAlpha as String: 1.0,
            kCGWindowBounds as String: window.bounds.dictionaryRepresentation]
        #expect(GuideWindow.visible(row, displays: [window.display]) == window)
        #expect(GuideWindow.visible(row, displays: []) == nil)
        row[kCGWindowIsOnscreen as String] = false
        #expect(GuideWindow.visible(row, displays: [window.display]) == nil)
        row[kCGWindowIsOnscreen as String] = true
        row[kCGWindowAlpha as String] = 0.0
        #expect(GuideWindow.visible(row, displays: [window.display]) == nil)
    }

    @Test func excludesOwnAppAndVaultsBeforeAskingForPixels() async {
        let capture = HandsFreeGuideCapture(window: { _ in window }, read: { _, _ in
            Issue.record("Unexpected capture")
            throw GuideCaptureError.empty
        })
        let me = ProcessIdentity(pid: getpid(), startSec: 1, startUsec: 2)
        for app in [GuideTarget(identity: me, name: "Fixture", bundleID: "example.fixture"),
                    GuideTarget(identity: target.identity, name: "Bitwarden", bundleID: "example.copy"),
                    GuideTarget(identity: target.identity, name: "Renamed", bundleID: "com.apple.Passwords")] {
            #expect(!capture.isFrontmost(app))
            await #expect(throws: GuideCaptureError.self) { _ = try await capture.capture(app) }
        }
    }

    @Test func missingOrPlaceholderFramesNeverLeaveTheCapture() throws {
        var frame = try picture()
        let blank = try picture(blank: true)
        #expect(HandsFreeGuideCapture.usable(frame))
        #expect(!HandsFreeGuideCapture.usable(blank))
        frame.captured = nil
        #expect(!HandsFreeGuideCapture.usable(frame))
        frame.captured = 1
        frame.windows = nil
        #expect(!HandsFreeGuideCapture.usable(frame))
        frame.windows = 1
        frame.jpeg = Data()
        #expect(!HandsFreeGuideCapture.usable(frame))
    }

    @Test func firstFrameIncludesNonfocusedFieldsAndRequiresKnownFocus() {
        let mask = SecureFieldMask()
        let a = CGRect(x: -100, y: 50, width: 40, height: 16)
        let b = a.offsetBy(dx: 0, dy: 20)
        let c = b.offsetBy(dx: 0, dy: 20)
        var focus = a
        let pid = target.id
        mask.trusted = { true }
        mask.focused = { scope in
            #expect(scope == .app(pid))
            return .secure(focus)
        }
        mask.scan = { process in
            #expect(process == pid)
            focus = b
            return .init(rects: [c])
        }
        #expect(SingleFrame.fields(mask, pid: pid) == .mask([a, b, c]))
        mask.focused = { _ in .unknown }
        #expect(SingleFrame.fields(mask, pid: pid) == .hold(.focusedUnknown))
        mask.focused = { _ in .webArea(page: 10) }
        mask.checkPage = { _ in .clean }
        #expect(SingleFrame.fields(mask, pid: pid) == .mask([c]))
        mask.focused = { _ in .webArea(page: 11) }
        mask.checkPage = { _ in .found }
        #expect(SingleFrame.fields(mask, pid: pid) == .hold(.webFieldUnknown))
    }

    @Test func validatesProcessAndGeometryAgainAfterCaptureAndBeforeDrawing() async throws {
        var current = target
        var layout = window
        let frame = try picture()
        let capture = HandsFreeGuideCapture(window: { $0 == current ? layout : nil }, read: { _, _ in frame })
        let one = try await capture.capture(target)
        #expect(capture.isCurrent(target, frame: one))
        #expect(one.mapping.display.x == -128)
        let two = try await capture.capture(target)
        #expect(!capture.isCurrent(target, frame: one))
        layout = GuideWindow(number: 18, bounds: window.bounds, display: window.display)
        #expect(!capture.isCurrent(target, frame: two))
        layout = window
        #expect(!capture.isCurrent(target, frame: two))
        let three = try await capture.capture(target)
        current = GuideTarget(identity: ProcessIdentity(pid: target.id, startSec: 101, startUsec: 1),
                              name: target.name, bundleID: target.bundleID)
        #expect(!capture.isCurrent(target, frame: three))
        await #expect(throws: GuideCaptureError.self) { _ = try await capture.capture(target) }
    }

    @Test func focusLostBeforeFrameArrives() async throws {
        var front = true
        let image = try picture()
        let capture = HandsFreeGuideCapture(window: { _ in front ? window : nil }, read: { _, _ in
            front = false
            return image
        })
        await #expect(throws: GuideCaptureError.self) { _ = try await capture.capture(target) }
    }

    @Test func timeoutAndStopDiscardLatePictures() async throws {
        let image = try picture()
        for stop in [true, false] {
            var held: CheckedContinuation<CapturedFrame, Never>?
            let capture = HandsFreeGuideCapture(timeout: stop ? 5_000_000_000 : 50_000_000,
                                                window: { _ in window }, read: { _, _ in
                await withCheckedContinuation { held = $0 }
            })
            let request = Task { try await capture.capture(target) }
            let deadline = ContinuousClock.now + .seconds(2)
            while held == nil, ContinuousClock.now < deadline { await Task.yield() }
            try #require(held != nil)
            if stop {
                capture.cancel()
                await #expect(throws: CancellationError.self) { _ = try await request.value }
            } else {
                await #expect(throws: GuideCaptureError.self) { _ = try await request.value }
            }
            held?.resume(returning: image)
            await Task.yield()
            #expect(!capture.isCurrent(target, frame: image))
        }
    }
}
