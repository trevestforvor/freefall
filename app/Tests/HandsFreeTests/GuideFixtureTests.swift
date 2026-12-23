import AppKit
import FreefallCore
import Testing
@testable import FreefallClient

/// Opt-in native smoke test. Only our child process is eligible for capture.
/// No microphone, network, input events or image files.
@Suite struct HandsFreeFixtureTests {
    static let optedIn = ProcessInfo.processInfo.environment["FREEFALL_GUIDE_FIXTURE"] == "1"

    @MainActor @Test(.enabled(if: HandsFreeFixtureTests.optedIn))
    func liveSampleWindowAndOverlay() async throws {
        _ = NSApplication.shared
        try #require(CGPreflightScreenCaptureAccess() && AXIsProcessTrusted())
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let exe = folder.appendingPathComponent("build/HandsFreeFixture.app/Contents/MacOS/FixtureApp")
        let child = Process()
        child.executableURL = exe
        child.environment = ["FIXTURE_ACTIVATE": "1", "PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory()]
        child.standardInput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        let capture = HandsFreeGuideCapture()
        defer { capture.cancel() }
        var target: GuideTarget?
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(100))
            guard child.isRunning else { break }
            if let found = HandsFreeGuideCapture.availableTargets().first(where: {
                $0.id == child.processIdentifier && $0.bundleID == "ai.freefall.fixture" && capture.isFrontmost($0)
            }) { target = found; break }
        }
        let fixture = try #require(target)
        try await Task.sleep(for: .milliseconds(500))
        let overlay = OverlayController()
        let guide = HandsFreeGuide(bundleID: fixture.bundleID, overlay: overlay)
        defer { guide.close() }
        var mark: GuideMark?
        guide.client.events.guide = { mark = $0 }
        overlay.show()
        overlay.model.set(state: .listening, text: "Guide test")
        try #require(child.isRunning && capture.isFrontmost(fixture))
        let frame = try await capture.capture(fixture)
        try #require(frame.cropped && frame.windows == 1 && !frame.jpeg.isEmpty)
        try #require(capture.isCurrent(fixture, frame: frame))
        let x = frame.width / 2, y = frame.height / 2
        let goal = frame.mapping.toGlobal(Double(x), Double(y))
        try #require(guide.present(x: x, y: y, answer: "Sample window", mapping: frame.mapping))
        #expect(mark?.point == CGPoint(x: goal.x, y: goal.y))
        #expect(overlay.model.holdUntil != nil)
        #expect(overlay.model.bubble?.text == "Sample window")
        try await Task.sleep(for: .milliseconds(850))
        #expect(capture.isCurrent(fixture, frame: frame))
    }
}
