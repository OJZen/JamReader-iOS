import Foundation
import ImageIO
import UIKit

nonisolated enum RemoteThumbnailImageDecoder {
    private static let decodeQueue = DispatchQueue(
        label: "JamReader.RemoteThumbnailImageDecoder",
        qos: .utility
    )

    static func image(from data: Data, maxPixelSize: Int) async -> UIImage? {
        await withCheckedContinuation { continuation in
            decodeQueue.async {
                let image = autoreleasepool { () -> UIImage? in
                    let options = [kCGImageSourceShouldCache: false] as CFDictionary
                    guard let source = CGImageSourceCreateWithData(data as CFData, options) else {
                        return nil
                    }

                    let thumbnailOptions: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize),
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceShouldCacheImmediately: true
                    ]
                    guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(
                        source, 0, thumbnailOptions as CFDictionary
                    ) else {
                        return nil
                    }
                    return UIImage(cgImage: thumbnail)
                }
                continuation.resume(returning: image)
            }
        }
    }
}
