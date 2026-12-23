import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// One decoder's scratch space plus at most 96 MiB of image buffers across all live
// requests. Only the decoder waits for space; generations release it independently.
final class SplashVision {
    private let decoder = NSLock(), space = NSCondition()
    private let capacity = 24 * 1024 * 1024 // pixels, charged at four bytes even after RGB packing
    private var resident = 0

    func withImages(_ urls: [String], cancelled: () -> Bool, _ body: ([SplashImage]) throws -> Void) throws {
        guard !urls.isEmpty else { return try body([]) }
        var held = 0
        defer { space.withLock { resident -= held; space.signal() } }
        let images = try decoder.withLock {
            try urls.map { url in
                guard !cancelled() else { throw CancellationError() }
                return try autoreleasepool {
                    try Self.prepare(url) { pixels in
                        guard held + pixels <= capacity else { throw SplashHTTPError(400, "Too many image pixels in this request") }
                        try space.withLock {
                            while resident + pixels > capacity { space.wait() }
                            guard !cancelled() else { throw CancellationError() }
                            held += pixels; resident += pixels
                        }
                    }
                }
            }
        }
        try body(images)
    }

    // Qwen smart_resize: one language token merges 2 × 2 patches of 16 × 16 pixels.
    // Round ties to even, as in upstream server/images.py.
    private static func size(_ width: Int, _ height: Int) -> (Int, Int) {
        let w = Double(width), h = Double(height), area = w * h
        var x = Int((w / 32).rounded(.toNearestOrEven)), y = Int((h / 32).rounded(.toNearestOrEven))
        if x * y > 4096 {
            let beta = sqrt(area / 4_194_304)
            x = max(1, Int(w / beta / 32)); y = max(1, Int(h / beta / 32))
        } else if x * y < 64 {
            let beta = sqrt(65_536 / area)
            x = Int(ceil(w * beta / 32)); y = Int(ceil(h * beta / 32))
        }
        return (x * 32, y * 32)
    }

    // Bound progressive JPEG work before invoking a codec. Skip length-delimited
    // sections (including embedded thumbnails) and stuffed bytes in the scan data.
    private static func boundedJPEG(_ data: Data) -> Bool {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard bytes.count >= 4, bytes[0] == 0xff, bytes[1] == 0xd8 else { return false }
            var i = 2, scans = 0
            while i + 1 < bytes.count {
                guard bytes[i] == 0xff else { i += 1; continue }
                let code = bytes[i + 1]
                if code == 0xff { i += 1; continue }
                i += 2
                if code == 0xd9 { return scans > 0 }
                if code < 0xc0 || (0xd0...0xd8).contains(code) { continue }
                if code == 0xda { scans += 1; if scans > 100 { return false } }
                guard i + 1 < bytes.count else { return false }
                let length = Int(bytes[i]) * 256 + Int(bytes[i + 1])
                guard length >= 2 else { return false }
                i += length
            }
            return false
        }
    }

    private static func prepare(_ url: String, reserve: (Int) throws -> Void) throws -> SplashImage {
        let invalid = SplashHTTPError(400, "Could not process image")
        guard url.utf8.count <= 8 * 1024 * 1024, let comma = url.utf8.prefix(32).firstIndex(of: 44) else { throw invalid }
        let format: UTType
        switch url[..<comma] {
        case "data:image/jpeg;base64", "data:image/jpg;base64": format = .jpeg
        case "data:image/png;base64": format = .png
        case "data:image/gif;base64": format = .gif
        case "data:image/webp;base64": format = .webP
        default: throw SplashHTTPError(400, "Expected a base64 JPEG, PNG, GIF or WebP data URL")
        }
        guard let bytes = Data(base64Encoded: String(url[url.index(after: comma)...])), !bytes.isEmpty else { throw invalid }
        switch format {
        case .jpeg: guard boundedJPEG(bytes) else { throw invalid }
        case .png: guard bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else { throw invalid }
        case .gif: guard bytes.starts(with: "GIF8".utf8) else { throw invalid }
        default: guard bytes.starts(with: "RIFF".utf8), bytes.dropFirst(8).starts(with: "WEBP".utf8) else { throw invalid }
        }
        guard let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let identifier = CGImageSourceGetType(source), identifier as String == format.identifier,
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { throw invalid }
        let depth = properties[kCGImagePropertyDepth] as? Int ?? 8
        let maxPixels = (depth > 8 ? 8 : 16) * 1024 * 1024
        guard width <= maxPixels / height, max(width, height) <= 200 * min(width, height) else {
            throw SplashHTTPError(400, "Image dimensions exceed the source pixel or aspect ratio limit")
        }
        var (w, h) = size(width, height)
        if let orientation = properties[kCGImagePropertyOrientation] as? Int, (5...8).contains(orientation) { swap(&w, &h) }
        try reserve(w * h)
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(max(width, height), max(w, h))]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let color = CGColorSpace(name: CGColorSpace.sRGB) else { throw invalid }
        // Quartz draws an upright sRGB image over white into RGBX. Pack in place;
        // Splash normalizes the tightly packed row-major RGB bytes on the GPU.
        var pixels = Data(count: w * h * 4)
        try pixels.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            let layout = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
            guard let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: color, bitmapInfo: layout) else { throw invalid }
            let bounds = CGRect(x: 0, y: 0, width: w, height: h)
            ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1); ctx.fill(bounds)
            ctx.interpolationQuality = .high; ctx.draw(image, in: bounds)
            for i in 0..<(w * h) {
                buffer[3*i] = buffer[4*i]; buffer[3*i+1] = buffer[4*i+1]; buffer[3*i+2] = buffer[4*i+2]
            }
        }
        pixels.removeLast(w * h)
        return SplashImage(offset: 0, tokens: w * h / 1024, gridHeight: h / 16, gridWidth: w / 16, pixels: pixels)
    }
}
