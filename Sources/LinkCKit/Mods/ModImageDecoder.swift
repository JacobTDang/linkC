import Foundation
import ImageIO

/// Turns an image file's bytes into a picture no bigger than a thumbnail, refusing one with more pixels than
/// linkC will decode. Run it off the main thread.
public enum ModImageDecoder {
    public enum Failure: Error, Equatable, Sendable {
        case unreadable
        case tooManyPixels(width: Int, height: Int)
    }

    /// The pixels of the biggest image decoded, and the longest side of the picture made from it.
    public static let pixelLimit = 40_000_000
    public static let thumbnailSize = 2048

    /// The size is read from the header first, so an image that would be huge is never decoded.
    public static func thumbnail(from data: Data, maxPixelSize: Int = thumbnailSize, pixelLimit: Int = pixelLimit) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 else { throw Failure.unreadable }
        guard width <= pixelLimit / height else { throw Failure.tooManyPixels(width: width, height: height) }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw Failure.unreadable }
        return image
    }
}
