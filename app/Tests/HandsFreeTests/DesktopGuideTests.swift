import AppKit
import FreefallCore
import Testing
@testable import FreefallClient
@testable import FreefallHandsFree

/// No workspace, permission dialog or capture service is touched. Geometry has
/// a negative origin and 2x backing scale to exercise the real Guide transform.
@MainActor final class GuideTestSurface {
    let target = GuideTarget(identity: ProcessIdentity(pid: 47, startSec: 11, startUsec: 0),
                             name: "Sample", bundleID: "example.sample")
    var window: GuideWindow? = GuideWindow(number: 1, bounds: CGRect(x: -550, y: 100, width: 500, height: 300),
        display: DisplayGeometry(id: 2, x: -900, y: 0, widthPt: 900, heightPt: 700, scale: 2))
    var captures = 0

    func frame() throws -> CapturedFrame {
        let ctx = try #require(CGContext(data: nil, width: 1000, height: 600, bitsPerComponent: 8,
            bytesPerRow: 4000, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(red: 0.95, green: 0.96, blue: 0.97, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 1000, height: 600))
        ctx.setFillColor(red: 0.08, green: 0.35, blue: 0.83, alpha: 1)
        ctx.fill(CGRect(x: 90, y: 210, width: 320, height: 180))
        ctx.setFillColor(red: 0, green: 0.5, blue: 0.25, alpha: 1)
        ctx.fill(CGRect(x: 590, y: 210, width: 320, height: 180))
        let image = try #require(ctx.makeImage())
        return CapturedFrame(jpeg: try #require(ScreenCapturer.jpeg(image, quality: 0.9)),
            seq: 1, ts: 1, width: 1000, height: 600, display: try #require(window?.area),
            changedRect: nil, cropped: true, windows: 1, captured: 0.9)
    }

    func source() -> HandsFreeGuideCapture {
        HandsFreeGuideCapture(window: { [self] _ in window }, read: { [self] _, _ in
            captures += 1
            return try frame()
        })
    }
}

@MainActor @Suite struct HandsFreeDesktopGuideTests {
    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        try #require(condition())
    }

    @Test func realGuideExecutorMapsThePointAndRefusesInput() throws {
        let screen = GuideTestSurface()
        let guide = HandsFreeGuide(bundleID: screen.target.bundleID, overlay: nil)
        let mapping = try screen.frame().mapping
        var marks: [GuideMark] = []
        var answers: [String] = []
        guide.client.events.guide = { marks.append($0) }
        guide.client.events.say = { answers.append($0) }
        #expect(guide.client.config.mode == .guide)
        #expect(guide.client.config.isPrivate)
        #expect(!guide.client.connection.isOpen)
        #expect(guide.client.executor.inputBackend == "none")
        let block = guide.client.executor.execute(.type(text: "unsafe"), mapping: mapping)
        #expect(!block.ok && block.planned.isEmpty)
        #expect(guide.present(x: 250, y: 300, answer: "The blue button.", mapping: mapping))
        let point = mapping.toGlobal(250, 300)
        #expect(marks.first?.point == CGPoint(x: point.x, y: point.y))
        #expect(!guide.present(x: 1000, y: 1, answer: "Out of bounds", mapping: mapping))
        #expect(!guide.present(x: 1, y: nil, answer: "Partial", mapping: mapping))
        #expect(!guide.present(x: nil, y: nil, answer: nil, mapping: mapping))
        #expect(!guide.present(x: 20, y: 10, answer: "One\nTwo", mapping: mapping))
        #expect(guide.present(x: nil, y: nil, answer: "No match.", mapping: mapping))
        #expect(marks.count == 1 && answers == ["The blue button.", "No match."])
    }

    @Test func onlyTheNewestQuestionCanPublish() async throws {
        let screen = GuideTestSurface()
        var saved: CheckedContinuation<GuideReply, Never>?
        var requests: [GuideRequest] = []
        let guide = DesktopGuide(capture: screen.source(), showsOverlay: false) { request in
            requests.append(request)
            if requests.count == 1 { return await withCheckedContinuation { saved = $0 } }
            return GuideReply(x: 250, y: 300, answer: "Corrected.")
        }
        guide.begin(screen.target)
        #expect(guide.checkFocus())
        guide.ask("Actually, blue.", correction: true)
        #expect(screen.captures == 0)
        guide.ask("Find green.", correction: false)
        try await wait { saved != nil }
        guide.speechBegan()
        guide.ask("Actually, blue.", correction: true)
        #expect(requests.count == 1)
        saved?.resume(returning: GuideReply(x: 750, y: 300, answer: "Stale."))
        try await wait { !guide.busy }
        #expect(guide.answer == "Corrected.")
        #expect(screen.captures == 2 && requests.last?.previous == "Find green.")
        guide.stopQuestion()
        guide.ask("Actually, green.", correction: true)
        #expect(guide.answer == nil && !guide.busy && screen.captures == 2)
        guide.end()
        #expect(guide.target == nil && !guide.entered)
    }

    @Test func changedWindowOrDisarmDropsReplies() async throws {
        for disarm in [false, true] {
            let screen = GuideTestSurface()
            var resumed = false
            var saved: CheckedContinuation<GuideReply, Never>?
            let guide = DesktopGuide(capture: screen.source(), showsOverlay: false) { _ in
                let result: GuideReply = await withCheckedContinuation { saved = $0 }
                resumed = true
                return result
            }
            guide.begin(screen.target)
            #expect(guide.checkFocus())
            guide.ask("Where is it?", correction: false)
            try await wait { saved != nil }
            if disarm { guide.end() } else { screen.window = nil }
            saved?.resume(returning: GuideReply(x: 250, y: 300, answer: "Stale."))
            try await wait { resumed && !guide.busy }
            #expect(guide.answer == nil)
            #expect(!guide.checkFocus())
        }
    }
}
