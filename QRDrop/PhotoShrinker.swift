import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Optional reduction of photos before sending. The result is another file, so it gets a `.jpg` name.
public nonisolated enum PhotoShrinker {
    public static let maximumPixels = 1_000

    public static func isPhoto(_ name: String) -> Bool {
        ["jpg", "jpeg", "png", "heic"].contains((name as NSString).pathExtension.lowercased())
    }

    /// Returns a smaller JPEG without the original's metadata, or `nil` if that would not save anything.
    public static func shrink(name: String, data: Data) -> (name: String, data: Data)? {
        guard isPhoto(name),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maximumPixels
              ] as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.6] as CFDictionary)
        guard CGImageDestinationFinalize(destination), output.length < data.count else { return nil }
        return ((name as NSString).deletingPathExtension + ".jpg", output as Data)
    }
}
