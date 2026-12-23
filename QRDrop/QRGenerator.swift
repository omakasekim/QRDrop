import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins
#if canImport(AppKit)
import AppKit
#endif
#if canImport(UIKit)
import UIKit
#endif

/// 고성능 선명한 QR 코드 생성 엔진
@MainActor
public final class QRGenerator {
    public static let shared = QRGenerator()
    
    // 메모리 캐시 (현재 세션의 QR 이미지 캐시)
    private var imageCache = NSCache<NSString, CGImageWrapper>()
    
    private final class CGImageWrapper {
        let image: CGImage
        init(image: CGImage) { self.image = image }
    }
    
    public init() {
        imageCache.countLimit = 200
    }
    
    /// Most UTF-8 bytes one code can hold at error correction level M (version 40).
    public nonisolated static let maxMessageBytes = 2_331

    // CIContext is thread-safe and expensive to create, so all frames share one.
    private nonisolated static let sharedContext = CIContext(options: [.useSoftwareRenderer: false])

    private nonisolated static func modules(for string: String) -> CIImage? {
        guard string.utf8.count <= maxMessageBytes else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage, output.extent.width > 0 else { return nil }
        return output
    }

    /// 텍스트로부터 고화질 흑백 QR 코드 CGImage 생성 (백그라운드 스레드에서 사용 가능)
    public nonisolated static func makeQRCode(from string: String, targetSize: CGFloat = 512) -> CGImage? {
        guard let code = modules(for: string) else { return nil }
        let scale = targetSize / code.extent.width
        let scaled = code.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return sharedContext.createCGImage(scaled, from: scaled.extent)
    }

    /// One frame of a transfer: a whole number of pixels per module, so edges stay sharp, in 8-bit gray.
    public nonisolated static func makeFrame(from string: String, pixelsPerModule: Int = 4) -> CGImage? {
        guard let code = modules(for: string) else { return nil }
        let scale = CGFloat(pixelsPerModule)
        let scaled = code.samplingNearest().transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return sharedContext.createCGImage(
            scaled, from: scaled.extent, format: .L8, colorSpace: CGColorSpace(name: CGColorSpace.linearGray))
    }

    public func generateQRCode(from string: String, targetSize: CGFloat = 512) -> CGImage? {
        let cacheKey = "\(Int(targetSize))_\(string)" as NSString
        if let cached = imageCache.object(forKey: cacheKey) {
            return cached.image
        }
        
        guard let cgImage = Self.makeQRCode(from: string, targetSize: targetSize) else { return nil }
        imageCache.setObject(CGImageWrapper(image: cgImage), forKey: cacheKey)
        return cgImage
    }
    
    /// 캐시 초기화
    public func clearCache() {
        imageCache.removeAllObjects()
    }
}
