import CoreImage
import CoreVideo
import Foundation
import ImageIO
import VideoToolbox

/// Shared canvas for Ninebot JPEG, Yadea JPEG, and Ninebot/ZEEHO H.264 outputs. Used only on the owning output queue/thread.
final class InstrumentVideoCanvas {
    private var bmsOverlay: CIImage?
    private var bmsConfiguration = ANTBMSCardConfiguration()
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private lazy var compositor = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
    private var cachedJPEG: Data?
    private var cachedBounds: CGRect?
    private var adaptiveQualityIndex = 0
    private var lowByteStreak = 0

    func setBMSOverlay(_ image: CGImage?, configuration: ANTBMSCardConfiguration) {
        bmsOverlay = image.map { CIImage(cgImage: $0) }
        bmsConfiguration = configuration
        cachedJPEG = nil
        adaptiveQualityIndex = 0
        lowByteStreak = 0
    }

    func jpeg(_ image: CVPixelBuffer, in bounds: CGRect, refresh: Bool) -> Data? {
        if refresh || cachedJPEG == nil || cachedBounds != bounds {
            cachedJPEG = autoreleasepool {
                compositor.jpegRepresentation(of: fittedCanvas(image, in: bounds),
                    colorSpace: colorSpace,
                    options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.8])
            }
            cachedBounds = bounds
        }
        return cachedJPEG
    }

    func boundedJPEG(_ image: CVPixelBuffer, in bounds: CGRect, refresh: Bool,
                     byteLimit: Int, qualities: [CGFloat]) -> Data? {
        if !refresh, let cachedJPEG, cachedBounds == bounds, cachedJPEG.count <= byteLimit {
            return cachedJPEG
        }
        guard !qualities.isEmpty else { return nil }
        if cachedBounds != bounds {
            adaptiveQualityIndex = 0
            lowByteStreak = 0
        }
        var startIndex = min(adaptiveQualityIndex, qualities.count - 1)
        if startIndex > 0, lowByteStreak >= 8 {
            startIndex -= 1
            lowByteStreak = 0
        }
        let result: (data: Data, qualityIndex: Int)? = autoreleasepool {
            guard let cgImage = renderCGImage(image, in: bounds) else { return nil }
            for index in startIndex..<qualities.count {
                if let data = Self.encodeJPEG(cgImage, quality: qualities[index]),
                   !data.isEmpty, data.count <= byteLimit {
                    return (data, index)
                }
            }
            return nil
        }
        if let result {
            cachedJPEG = result.data
            cachedBounds = bounds
            adaptiveQualityIndex = result.qualityIndex
            if result.qualityIndex > 0, result.data.count <= (byteLimit * 72) / 100 {
                lowByteStreak += 1
            } else {
                lowByteStreak = 0
            }
            return result.data
        }
        return nil
    }

    /// Fast path: when source matches destination 1:1 with no BMS overlay, convert the CVPixelBuffer
    /// directly to a CGImage and skip Core Image software scaling completely.
    private func renderCGImage(_ image: CVPixelBuffer, in bounds: CGRect) -> CGImage? {
        let targetWidth = Int(bounds.width.rounded())
        let targetHeight = Int(bounds.height.rounded())
        if bmsOverlay == nil,
           CVPixelBufferGetWidth(image) == targetWidth,
           CVPixelBufferGetHeight(image) == targetHeight {
            var direct: CGImage?
            if VTCreateCGImageFromCVPixelBuffer(image, options: nil, imageOut: &direct) == noErr,
               let direct {
                return direct
            }
        }
        let canvas = fittedCanvas(image, in: bounds)
        return compositor.createCGImage(canvas, from: bounds, format: .RGBA8,
                                        colorSpace: colorSpace, deferred: false)
    }

    private static func encodeJPEG(_ image: CGImage, quality: CGFloat) -> Data? {
        guard let buffer = CFDataCreateMutable(kCFAllocatorDefault, 0),
              let destination = CGImageDestinationCreateWithData(buffer, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        let options: CFDictionary = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        CGImageDestinationAddImage(destination, image, options)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return buffer as Data
    }

    private enum CanvasError: LocalizedError {
        case allocation(CVReturn)
        var errorDescription: String? {
            switch self { case .allocation(let status): "无法分配仪表缩放画面（\(status)）" }
        }
    }

    func fittedImage(_ image: CVPixelBuffer, width: Int, height: Int) throws -> CVPixelBuffer {
        if bmsOverlay == nil, CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height { return image }
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                         [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let buffer else { throw CanvasError.allocation(status) }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        autoreleasepool {
            compositor.render(fittedCanvas(image, in: bounds), to: buffer, bounds: bounds, colorSpace: colorSpace)
        }
        return buffer
    }

    func fittedCanvas(_ image: CVPixelBuffer, in bounds: CGRect) -> CIImage {
        let source = CIImage(cvPixelBuffer: image)
        let scale = min(bounds.width / source.extent.width, bounds.height / source.extent.height)
        let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let positioned = scaled.transformed(by: CGAffineTransform(
            translationX: (bounds.width - scaled.extent.width) / 2,
            y: (bounds.height - scaled.extent.height) / 2))
        let canvas = positioned.composited(over: CIImage(color: .black)).cropped(to: bounds)
        guard let bmsOverlay else { return canvas }
        return BMSVideoCompositor.composite(bmsOverlay, configuration: bmsConfiguration, over: canvas, in: bounds)
    }
}

/// Core Image uses bottom-left coordinates; the shared configuration returns a top-left frame.
enum BMSVideoCompositor {
    static func composite(_ overlay: CIImage?, configuration: ANTBMSCardConfiguration,
                          over canvas: CIImage, in bounds: CGRect) -> CIImage {
        guard let overlay else { return canvas }
        let frame = configuration.overlayFrame(in: bounds, imageSize: overlay.extent.size)
        guard frame.width > 0, frame.height > 0 else { return canvas }
        let normalized = overlay.transformed(by: CGAffineTransform(translationX: -overlay.extent.minX, y: -overlay.extent.minY))
        let scaled = normalized.transformed(by: CGAffineTransform(scaleX: frame.width / overlay.extent.width,
                                                                  y: frame.height / overlay.extent.height))
        let positioned = scaled.transformed(by: CGAffineTransform(translationX: frame.minX,
            y: bounds.maxY - (frame.maxY - bounds.minY)))
        return positioned.composited(over: canvas).cropped(to: bounds)
    }
}
