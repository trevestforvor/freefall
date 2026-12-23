import CoreImage
import Foundation
import FreefallCore
import Testing
@testable import FreefallClient

@Suite struct WebGoalFrameTests {
    // Window on a second display. The frame is downscaled from Retina, so
    // neither AX points nor backing pixels are screenshot coordinates.
    private let area = DisplayGeometry(id: 3, x: -700, y: -80, widthPt: 400, heightPt: 240, scale: 2)
    private let viewport = CGRect(x: -679.5, y: -11.5, width: 320, height: 160)

    private func fixture() throws -> CapturedFrame {
        let image = MaskTests.image(600, 360) { x, y in
            (130..<280).contains(x) && (180..<250).contains(y) ? 96 : 230
        }
        let jpeg = try #require(ScreenCapturer.jpeg(image, quality: 0.8, context: CIContext()))
        return CapturedFrame(jpeg: jpeg, seq: 42, ts: 1.5, width: 600, height: 360, display: area,
                             changedRect: [1, 2, 3, 4], cropped: true, windows: 1, captured: 1.2)
    }

    @Test func masksBrowserUIAndPreservesPageCoordinates() throws {
        let frame = try fixture()
        let page = try WebGoalFrame.mask(frame, viewport: viewport)
        #expect(page.seq == frame.seq && page.mapping == frame.mapping)
        #expect(page.changedRect == frame.changedRect && page.ts == frame.ts && page.captured == frame.captured)
        #expect(page.windows == 1 && page.cropped && page.jpeg != frame.jpeg)
        let decoded = MaskTests.luma(page.jpeg)
        #expect(decoded.w == frame.width && decoded.h == frame.height)
        // Only x=30.75...510.75 and y=102.75...342.75 can belong to the page.
        let outside = MaskTests.litOutside(decoded, box: (31, 103, 510, 342), slack: 0)
        #expect(outside.lit == 0)
        #expect(decoded.px[290 * decoded.w + 400] > 200)
        #expect((75...115).contains(Int(decoded.px[205 * decoded.w + 210])))
        #expect(decoded.px[104 * decoded.w + 250] < 12)
    }

    @Test func invalidOrUnboundedViewportCannotExposeTheWindow() throws {
        let frame = try fixture()
        for rect in [CGRect.null, .infinite, .zero, viewport.offsetBy(dx: -21, dy: 0),
                     viewport.offsetBy(dx: 0, dy: 13), CGRect(x: -600, y: 0, width: 20, height: 70),
                     CGRect(x: CGFloat.nan, y: 0, width: 100, height: 100),
                     CGRect(x: -500, y: 10, width: -100, height: 100)] {
            #expect(throws: GuideCaptureError.self) { _ = try WebGoalFrame.mask(frame, viewport: rect) }
        }
    }

    @Test func malformedImageOrCaptureMetadataHasNoFallback() throws {
        let frame = try fixture()
        let mutations: [(inout CapturedFrame) -> Void] = [
            { $0.cropped = false }, { $0.windows = 2 }, { $0.captured = nil },
            { $0.width += 1 }, { $0.height = 0 }, { $0.display.widthPt = .infinity },
            { $0.display.scale = 0 }, { $0.display.x = .nan },
            { $0.jpeg = Data() }, { $0.jpeg.removeLast(2) }, { $0.jpeg = Data([0xff, 0xd8, 0xff, 0xd9]) }
        ]
        for mutate in mutations {
            var rejected = frame
            mutate(&rejected)
            #expect(throws: GuideCaptureError.self) { _ = try WebGoalFrame.mask(rejected, viewport: viewport) }
        }
    }
}
