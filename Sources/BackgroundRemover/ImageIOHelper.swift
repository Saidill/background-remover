import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ImageError: LocalizedError {
    case cannotRead
    case noSubject
    case renderFailed
    case cannotWrite

    var errorDescription: String? {
        switch self {
        case .cannotRead: return "Could not read this image."
        case .noSubject: return "No foreground subject was found in this image."
        case .renderFailed: return "Failed to render the edited image."
        case .cannotWrite: return "Could not save the image."
        }
    }
}

/// The original image exactly as stored on disk: raw (unrotated) pixels plus every metadata property.
struct SourceImage: @unchecked Sendable {
    let url: URL
    let cgImage: CGImage
    let properties: [CFString: Any]
    let type: UTType
    let fileSize: Int

    var width: Int { cgImage.width }
    var height: Int { cgImage.height }

    var orientation: CGImagePropertyOrientation {
        let raw = (properties[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value ?? 1
        return CGImagePropertyOrientation(rawValue: raw) ?? .up
    }

    var dpi: Double? {
        (properties[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue
    }

    var profileName: String? { properties[kCGImagePropertyProfileName] as? String }

    /// Pixel size as displayed (after applying the orientation tag).
    var uprightSize: CGSize {
        switch orientation {
        case .left, .right, .leftMirrored, .rightMirrored: return CGSize(width: height, height: width)
        default: return CGSize(width: width, height: height)
        }
    }

    /// Downscaled copy (raw orientation, same metadata) for fast interactive previews.
    /// Returns `self` when the image is already small enough.
    func proxy(maxSide: Int = 2048) -> SourceImage {
        guard max(width, height) > maxSide,
              let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: false, // keep raw layout; orientation tag still applies
                  kCGImageSourceThumbnailMaxPixelSize: maxSide,
              ] as CFDictionary)
        else { return self }
        return SourceImage(url: url, cgImage: thumb, properties: properties, type: type, fileSize: fileSize)
    }

    static func load(from url: URL) throws -> SourceImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let typeID = CGImageSourceGetType(source),
              // No options: full resolution, no thumbnailing, no orientation transform.
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { throw ImageError.cannotRead }

        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return SourceImage(
            url: url,
            cgImage: image,
            properties: props,
            type: UTType(typeID as String) ?? .png,
            fileSize: size
        )
    }
}

enum ImageWriter {
    static let writableTypes: Set<String> = {
        let ids = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        return Set(ids)
    }()

    static func supportsAlpha(_ type: UTType) -> Bool {
        type.conforms(to: .png) || type.conforms(to: .tiff) || type.conforms(to: .heic) || type.conforms(to: .pdf)
    }

    /// Formats the user can pick from in the save menu. PDF is written via CGPDFContext, not ImageIO.
    static func choices(transparent: Bool) -> [UTType] {
        [UTType.png, .tiff, .heic, .jpeg].filter {
            writableTypes.contains($0.identifier) && (!transparent || supportsAlpha($0))
        } + [.pdf]
    }

    /// Keep the original format whenever possible. When transparency is needed but the original
    /// can't store it (JPEG), use HEIC — small and transparent — instead of a 4–5× larger PNG.
    static func outputType(for source: SourceImage, transparent: Bool) -> UTType {
        let original = source.type
        guard writableTypes.contains(original.identifier) else { return .png }
        if transparent && !supportsAlpha(original) {
            return isLossy(original) && writableTypes.contains(UTType.heic.identifier) ? .heic : .png
        }
        return original
    }

    static func isLossy(_ type: UTType) -> Bool {
        type.conforms(to: .jpeg) || type.conforms(to: .heic) || type.conforms(to: .pdf)
    }

    /// Encodes in memory with all of the source's metadata (EXIF, GPS, TIFF, IPTC, DPI, orientation).
    /// `quality` applies to JPEG/HEIC/PDF only.
    static func encode(_ image: CGImage, type: UTType, quality: Double?, source: SourceImage) throws -> Data {
        if type.conforms(to: .pdf) { return try encodePDF(image, quality: quality ?? 0.92, source: source) }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)
        else { throw ImageError.cannotWrite }
        var props = source.properties
        // Pixel layout of `image` matches the source exactly, so orientation & DPI stay valid.
        props[kCGImagePropertyPixelWidth] = image.width
        props[kCGImagePropertyPixelHeight] = image.height
        if isLossy(type) { props[kCGImageDestinationLossyCompressionQuality] = quality ?? 0.92 }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ImageError.cannotWrite }
        return data as Data
    }

    /// Single-page PDF. Color is embedded as JPEG (passed through untouched as DCTDecode, so the file stays
    /// photo-sized); transparency becomes a small Flate-compressed soft mask. The page is sized from the
    /// source DPI and drawn upright, since PDF has no orientation tag.
    static func encodePDF(_ image: CGImage, quality: Double, source: SourceImage) throws -> Data {
        let alpha = hasAlpha(image) ? try alphaMask(of: image) : nil
        let color = alpha == nil ? image : try unpremultipliedRGB(image)
        let jpeg = try encode(color, type: .jpeg, quality: quality, source: source)
        guard let jsrc = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let jpegImage = CGImageSourceCreateImageAtIndex(jsrc, 0, nil)
        else { throw ImageError.cannotWrite }

        let raw = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        var transform = CIImage(cgImage: image).orientationTransform(for: source.orientation)
        let upright = raw.applying(transform)
        transform = transform.concatenating(CGAffineTransform(translationX: -upright.minX, y: -upright.minY))

        let scale = 72 / (source.dpi ?? 72)
        var page = CGRect(x: 0, y: 0, width: upright.width * scale, height: upright.height * scale)
        let data = NSMutableData()
        let info: [CFString: Any] = [
            kCGPDFContextTitle: source.url.deletingPathExtension().lastPathComponent,
            kCGPDFContextCreator: "Background Remover",
        ]
        guard let consumer = CGDataConsumer(data: data),
              let ctx = CGContext(consumer: consumer, mediaBox: &page, info as CFDictionary)
        else { throw ImageError.cannotWrite }
        ctx.beginPDFPage(nil)
        ctx.scaleBy(x: scale, y: scale)
        ctx.concatenate(transform)
        ctx.interpolationQuality = .none
        if let alpha { ctx.clip(to: raw, mask: alpha) }
        ctx.draw(jpegImage, in: raw)
        ctx.endPDFPage()
        ctx.closePDF()
        return data as Data
    }

    private static func hasAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: return true
        }
    }

    /// 8-bit gray image of the alpha channel, usable as a soft mask (white = opaque).
    private static func alphaMask(of image: CGImage) throws -> CGImage {
        let w = image.width, h = image.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)
        else { throw ImageError.renderFailed }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let bytes = ctx.data, let provider = CGDataProvider(data: Data(bytes: bytes, count: w * h) as CFData),
              let mask = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
                                 space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: provider,
                                 decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw ImageError.renderFailed }
        return mask
    }

    /// Opaque RGB copy with alpha divided out, so semi-transparent edges keep their true color
    /// once the soft mask is applied (no dark fringe).
    private static func unpremultipliedRGB(_ image: CGImage) throws -> CGImage {
        let w = image.width, h = image.height
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let base = ctx.data?.assumingMemoryBound(to: UInt8.self)
        else { throw ImageError.renderFailed }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let px = UnsafeMutableBufferPointer(start: base, count: ctx.bytesPerRow * h)
        for row in 0..<h {
            var i = row * ctx.bytesPerRow
            for _ in 0..<w {
                let a = Int(px[i + 3])
                if a > 0 && a < 255 {
                    px[i] = UInt8(min(255, Int(px[i]) * 255 / a))
                    px[i + 1] = UInt8(min(255, Int(px[i + 1]) * 255 / a))
                    px[i + 2] = UInt8(min(255, Int(px[i + 2]) * 255 / a))
                }
                px[i + 3] = 255
                i += 4
            }
        }
        guard let out = ctx.makeImage() else { throw ImageError.renderFailed }
        return out // alpha is 255 everywhere now; the JPEG encoder drops it
    }

    static func encode(_ image: CGImage, type: UTType, preset: ExportQuality, source: SourceImage) throws -> Data {
        guard isLossy(type) else { return try encode(image, type: type, quality: nil, source: source) }
        let match = try encodeMatchingSize(image, type: type, target: source.fileSize, source: source)
        if preset == .original { return match.data }
        return try encode(image, type: type, quality: preset.quality(matching: match.quality), source: source)
    }

    /// Binary-searches the lossy quality so the file lands close to `target` bytes (within ±5%).
    static func encodeMatchingSize(_ image: CGImage, type: UTType, target: Int,
                                   source: SourceImage) throws -> (data: Data, quality: Double) {
        guard target > 0 else { return (try encode(image, type: type, quality: 0.85, source: source), 0.85) }
        var lo = 0.3, hi = 1.0
        var best: (data: Data, quality: Double)?
        for _ in 0..<7 {
            let q = (lo + hi) / 2
            let d = try encode(image, type: type, quality: q, source: source)
            if best.map({ abs($0.data.count - target) > abs(d.count - target) }) ?? true { best = (d, q) }
            if abs(d.count - target) <= target / 20 { break }
            if d.count > target { hi = q } else { lo = q }
        }
        return best!
    }

    static func write(_ image: CGImage, to url: URL, type: UTType, preset: ExportQuality, source: SourceImage) throws {
        try encode(image, type: type, preset: preset, source: source).write(to: url, options: .atomic)
    }
}

enum ExportQuality: String, CaseIterable, Identifiable, Sendable {
    case high = "High"
    case original = "Original"
    case low = "Low"
    var id: String { rawValue }

    /// Lossy quality for this preset, relative to the quality that reproduces the original's size,
    /// so High ≥ Original ≥ Low always holds.
    func quality(matching q: Double) -> Double {
        switch self {
        case .high: return min(1, max(0.92, q + 0.06))
        case .original: return q
        case .low: return max(0.3, min(0.6, q - 0.25))
        }
    }

    var subtitle: String {
        switch self {
        case .high: return "Visually lossless"
        case .original: return "Same size as source"
        case .low: return "Smallest file"
        }
    }
}
