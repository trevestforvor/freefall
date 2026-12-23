import CoreImage
import Foundation
import ImageIO

/// Shares only the verified page viewport. Keep the window-sized coordinate
/// system so control IDs, overlay points and capture freshness still agree.
public enum WebGoalFrame {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    public static func mask(_ frame: CapturedFrame, viewport: CGRect) throws -> CapturedFrame {
        let area = frame.display
        let bounds = CGRect(x: area.x, y: area.y, width: area.widthPt, height: area.heightPt)
        guard frame.cropped, frame.windows == 1, frame.captured != nil,
              (16...1280).contains(frame.width), (16...1280).contains(frame.height),
              [area.x, area.y, area.widthPt, area.heightPt, area.scale, bounds.maxX, bounds.maxY,
               viewport.origin.x, viewport.origin.y, viewport.size.width, viewport.size.height].allSatisfy(\.isFinite),
              area.widthPt >= 1, area.heightPt >= 1, area.scale > 0,
              viewport.size.width > 0, viewport.size.height > 0, bounds.contains(viewport)
        else { throw GuideCaptureError.changed }

        // Round inward in screenshot pixels, leaving a JPEG chroma block and
        // a small interpolation margin between visible data and browser UI.
        let sx = Double(frame.width) / area.widthPt, sy = Double(frame.height) / area.heightPt
        let left = ceil((viewport.minX - area.x) * sx) + 18
        let top = ceil((viewport.minY - area.y) * sy) + 18
        let right = floor((viewport.maxX - area.x) * sx) - 18
        let bottom = floor((viewport.maxY - area.y) * sy) - 18
        guard left >= 0, top >= 0, right <= Double(frame.width), bottom <= Double(frame.height),
              right - left >= 16, bottom - top >= 16 else { throw GuideCaptureError.empty }

        guard frame.jpeg.count <= 2_900_000, frame.jpeg.starts(with: [0xff, 0xd8]),
              frame.jpeg.suffix(2) == Data([0xff, 0xd9]),
              let source = CGImageSourceCreateWithData(frame.jpeg as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              info[kCGImagePropertyPixelWidth] as? Int == frame.width,
              info[kCGImagePropertyPixelHeight] as? Int == frame.height,
              (info[kCGImagePropertyOrientation] as? Int ?? 1) == 1,
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              image.width == frame.width, image.height == frame.height
        else { throw GuideCaptureError.empty }

        let rect = [Int(left), Int(top), Int(right - left), Int(bottom - top)]
        let page = ScreenCapturer.masked(CIImage(cgImage: image), rects: [rect], height: frame.height)
        guard let jpeg = ScreenCapturer.jpeg(page, quality: 0.85, context: context),
              jpeg.count <= 2_900_000 else { throw GuideCaptureError.empty }
        var result = frame
        result.jpeg = jpeg
        return result
    }
}
