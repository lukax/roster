import CoreGraphics
import Darwin
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import Vision

struct ChatAttachment: Identifiable, Sendable {
    enum Content: Sendable {
        case text(String)
        case image(jpeg: Data)
    }

    let id = UUID()
    let name: String
    let content: Content

    private struct ImportError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "tif", "tiff", "bmp"]
    private static let textExtensions: Set<String> = ["txt", "md", "json", "jsonl", "csv", "log",
        "swift", "py", "js", "ts", "jsx", "tsx", "sh", "zsh", "bash", "yaml", "yml", "toml", "html", "css",
        "xml", "sql", "c", "h", "cpp", "hpp", "rs", "go", "java", "rb", "kt", "conf", "ini"]
    static let maxImageBytes = 4 * 1024 * 1024
    private static let maxPDFBytes = 8 * 1024 * 1024
    private static let maxPDFPages = 24
    private static let maxTextBytes = 32 * 1024
    private static let maxExtractedBytes = 64 * 1024
    private static let maxImageEdge = 2048

    private static func validatedFile(_ url: URL) throws -> (path: String, name: String) {
        let path = url.path(percentEncoded: false)
        guard url.isFileURL, [nil, "", "localhost"].contains(url.host?.lowercased()),
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              path.hasPrefix("/"), !path.utf8.contains(0), !url.hasDirectoryPath else {
            throw ImportError("Choose a local file, not a folder or URL.")
        }
        let components = path.split(separator: "/")
        guard let last = components.last, !components.contains(".."), !components.contains(".") else {
            throw ImportError("Choose the file directly, without path traversal.")
        }
        let name = String(last), lower = name.lowercased()
        guard !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains), !lower.hasPrefix("."),
              !["credential", "secret", "password", "netrc", "authorized_keys", "known_hosts"].contains(where: lower.contains),
              !["id_rsa", "id_ed25519", "id_ecdsa", "id_dsa"].contains(where: lower.hasPrefix) else {
            throw ImportError("\(name) looks sensitive; not attached.")
        }
        // File providers and NSTemporaryDirectory commonly spell these two system
        // directories via root symlinks. Use their fixed Darwin paths, never resolve
        // user-controlled symlinks in the remaining components.
        if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") { return ("/private" + path, name) }
        return (path, name)
    }

    // Snapshot the short-lived file representation while its item-provider callback
    // owns it. Such files need not have a filename extension.
    static func imageBytes(at url: URL) throws -> Data {
        let (path, name) = try validatedFile(url)
        return try localData(url, path: path, name: name, limit: maxImageBytes)
    }

    // Synchronous by design: callers perform file I/O, decoding and local OCR off the main actor.
    // Only the snapshot survives the import; the attachment never grants access to a path.
    static func read(_ url: URL) throws -> ChatAttachment {
        let (path, name) = try validatedFile(url)
        let lower = name.lowercased()
        let ext = (lower as NSString).pathExtension
        let limit: Int
        if imageExtensions.contains(ext) { limit = maxImageBytes }
        else if ext == "pdf" { limit = maxPDFBytes }
        else if textExtensions.contains(ext) || lower.hasSuffix(".env.example") || lower == "env.example" { limit = maxTextBytes }
        else { throw ImportError("Unsupported file: \(name). Choose a UTF-8 text file, PDF or image.") }

        let data = try localData(url, path: path, name: name, limit: limit)
        let content: Content
        if ext == "pdf" { content = .text(try pdfText(data, name: name)) }
        else if imageExtensions.contains(ext) { content = try imageContent(data, name: name) }
        else {
            guard let text = String(data: data, encoding: .utf8) else { throw ImportError("\(name) is not UTF-8 text.") }
            guard !text.unicodeScalars.contains(where: {
                $0.value != 9 && $0.value != 10 && $0.value != 13 && ($0.value < 32 || (127...159).contains($0.value))
            }) else { throw ImportError("\(name) contains binary data; not attached.") }
            content = .text(text)
        }
        return ChatAttachment(name: name, content: content)
    }

    private static func localData(_ url: URL, path: String, name: String, limit: Int) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let denied = ImportError("\(name) must be a local, downloaded regular file, not a link, hidden item or folder.")
        let kind = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, scope = IOPOL_SCOPE_THREAD
        let previous = getiopolicy_np(kind, scope)
        guard previous >= 0, setiopolicy_np(kind, scope, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else { throw denied }
        defer { _ = setiopolicy_np(kind, scope, previous) }
        // NOFOLLOW_ANY covers every component atomically. Decode from these bounded bytes,
        // never by reopening a path after checking its metadata.
        let fd = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw denied }
        defer { close(fd) }
        var info = stat(), volume = statfs()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_flags & UInt32(UF_HIDDEN | SF_DATALESS) == 0, fstatfs(fd, &volume) == 0,
              volume.f_flags & UInt32(MNT_LOCAL) != 0 else { throw denied }
        guard info.st_size > 0 else { throw ImportError("\(name) is empty.") }
        guard info.st_size <= limit else { throw ImportError("\(name) exceeds the \(limit / 1024) KiB file limit.") }
        let size = Int(info.st_size), changed = ImportError("\(name) changed or could not be read; drop it again.")
        var data = Data(count: size)
        try data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            var offset = 0
            while offset < size {
                let count = Darwin.read(fd, bytes.baseAddress!.advanced(by: offset), size - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw changed }
                offset += count
            }
        }
        var after = stat()
        guard fstat(fd, &after) == 0, after.st_size == info.st_size,
              after.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec else { throw changed }
        return data
    }

    private static func imageContent(_ data: Data, name: String) throws -> Content {
        let invalid = ImportError("Could not decode the image in \(name).")
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let identifier = CGImageSourceGetType(source), let ext = UTType(identifier as String)?.preferredFilenameExtension,
              imageExtensions.contains(ext.lowercased()), CGImageSourceGetCount(source) > 0 else { throw invalid }
        guard CGImageSourceGetCount(source) == 1 else { throw ImportError("\(name) has multiple frames. Export a single image to attach.") }
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int, let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { throw invalid }
        guard width <= 64_000_000 / height else { throw ImportError("\(name) exceeds the 64-megapixel image limit.") }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: maxImageEdge]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw invalid }
        let jpeg = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil) else { throw invalid }
        let properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.82,
            kCGImageDestinationBackgroundColor: CGColor(gray: 1, alpha: 1)]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw invalid }
        guard jpeg.length <= maxImageBytes else { throw ImportError("\(name) exceeds the 4 MiB converted image limit.") }
        return .image(jpeg: jpeg as Data)
    }

    // Only called for a text-only model, with the normalized JPEG produced above.
    static func imageText(_ jpeg: Data) throws -> String? {
        guard !jpeg.isEmpty, jpeg.count <= maxImageBytes else { throw ImportError("Invalid attached image size.") }
        return try recognizedText(VNImageRequestHandler(data: jpeg), name: "the attached image")
    }

    private static func recognizedText(_ handler: VNImageRequestHandler, name: String) throws -> String? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        do { try handler.perform([request]) }
        catch { throw ImportError("Could not recognize text on \(name).") }
        var text = "", bytes = 0
        for observation in request.results ?? [] {
            guard let line = observation.topCandidates(1).first?.string, !line.isEmpty else { continue }
            bytes += line.utf8.count + (text.isEmpty ? 0 : 1)
            guard bytes <= maxExtractedBytes else { throw ImportError("Text from \(name) exceeds 64 KiB.") }
            if !text.isEmpty { text += "\n" }
            text += line
        }
        return text.isEmpty ? nil : text
    }

    private static func pdfText(_ data: Data, name: String) throws -> String {
        guard let document = PDFDocument(data: data) else { throw ImportError("Could not open \(name) as a PDF.") }
        guard !document.isLocked, document.allowsCopying else { throw ImportError("\(name) is locked or disallows text extraction.") }
        let count = document.pageCount
        guard (1...maxPDFPages).contains(count) else { throw ImportError("\(name) must have 1–\(maxPDFPages) pages; it has \(count).") }
        var text = "", bytes = 0, hasText = false
        let overflow = ImportError("Text from \(name) exceeds 64 KiB; attach a shorter PDF.")
        for index in 0..<count {
            try autoreleasepool {
                try Task.checkCancellation()
                let label = "page \(index + 1) of \(name)"
                guard let page = document.page(at: index) else { throw ImportError("Could not read \(label).") }
                guard page.numberOfCharacters <= maxExtractedBytes else { throw overflow }
                let embedded = page.string?.trimmingCharacters(in: .whitespacesAndNewlines)
                let body: String?
                if let embedded, !embedded.isEmpty { body = embedded }
                else {
                    guard let bitmap = renderedPage(page) else { throw ImportError("Could not render \(label) for text recognition.") }
                    body = try recognizedText(VNImageRequestHandler(cgImage: bitmap), name: label)
                }
                let section = (index == 0 ? "" : "\n\n") + "[Page \(index + 1)]\n"
                let value = body ?? "[No readable text on this page.]"
                bytes += section.utf8.count + value.utf8.count
                guard bytes <= maxExtractedBytes else { throw overflow }
                text += section
                text += value
                if body != nil { hasText = true }
            }
        }
        guard hasText else { throw ImportError("No readable text found in \(name), including after text recognition.") }
        return text
    }

    // Quartz applies the crop box and page rotation. Render directly into a bounded
    // grayscale bitmap; no AppKit screen or view state is involved on the worker thread.
    private static func renderedPage(_ page: PDFPage) -> CGImage? {
        guard let pdf = page.pageRef else { return nil }
        let box = pdf.getBoxRect(.cropBox)
        guard box.width.isFinite, box.height.isFinite, box.width > 0, box.height > 0 else { return nil }
        let rotated = pdf.rotationAngle % 180 != 0
        let longEdge = max(box.width, box.height)
        let width = max(1, Int(((rotated ? box.height : box.width) / longEdge * CGFloat(maxImageEdge)).rounded()))
        let height = max(1, Int(((rotated ? box.width : box.height) / longEdge * CGFloat(maxImageEdge)).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(rect)
        context.concatenate(pdf.getDrawingTransform(.cropBox, rect: rect, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(pdf)
        return context.makeImage()
    }
}
