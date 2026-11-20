import AppKit
import ImageIO
import PDFKit
import UniformTypeIdentifiers

// MARK: - Signature images

/// A reusable signature image, stored as a transparent PNG in Application Support.
struct Signature: Identifiable, Hashable, @unchecked Sendable {
    let id: String
    let url: URL
    let image: CGImage

    var aspect: CGFloat { CGFloat(image.width) / CGFloat(max(1, image.height)) }

    static func == (a: Signature, b: Signature) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

enum SignatureLibrary {
    static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Cutout/Signatures", isDirectory: true)
    }

    static func all() -> [Signature] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return files.filter { $0.pathExtension.lowercased() == "png" }
            .sorted {
                let a = (try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                return a > b
            }
            .compactMap(load)
    }

    static func load(_ url: URL) -> Signature? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        return Signature(id: url.lastPathComponent, url: url, image: img)
    }

    /// Imports any image. Photos/scans of ink on paper get the paper removed; images that are
    /// already transparent are kept as-is. Both are cropped to the ink.
    static func importImage(_ url: URL, removePaper: Bool) throws -> Signature {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let pw = props[kCGImagePropertyPixelWidth] as? Int, let ph = props[kCGImagePropertyPixelHeight] as? Int,
              let raw = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true, // honor EXIF orientation (phone photos)
                  kCGImageSourceThumbnailMaxPixelSize: max(pw, ph),  // full resolution: never downscale
              ] as CFDictionary)
        else { throw ImageError.cannotRead }
        let hasAlpha = ![.none, .noneSkipFirst, .noneSkipLast].contains(raw.alphaInfo)
        guard let cleaned = SignatureCleaner.process(raw, removePaper: removePaper && !hasAlpha)
        else { throw ImageError.renderFailed }

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let dest = folder.appendingPathComponent("\(UUID().uuidString).png")
        guard let d = CGImageDestinationCreateWithURL(dest as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw ImageError.cannotWrite }
        CGImageDestinationAddImage(d, cleaned, nil)
        guard CGImageDestinationFinalize(d) else { throw ImageError.cannotWrite }
        return Signature(id: dest.lastPathComponent, url: dest, image: cleaned)
    }

    static func delete(_ sig: Signature) { try? FileManager.default.removeItem(at: sig.url) }
}

/// Turns a photo of a signature into transparent ink, cropped to the strokes.
enum SignatureCleaner {
    static func process(_ image: CGImage, removePaper: Bool) -> CGImage? {
        let w = image.width, h = image.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        if removePaper {
            // Paper level = bright percentile (robust to uneven lighting being slightly grey).
            var hist = [Int](repeating: 0, count: 256)
            for i in stride(from: 0, to: px.count, by: 4) {
                hist[Int((Int(px[i]) * 299 + Int(px[i + 1]) * 587 + Int(px[i + 2]) * 114) / 1000)] += 1
            }
            var acc = 0, paper = 255
            for v in stride(from: 255, through: 0, by: -1) {
                acc += hist[v]
                if acc >= w * h / 2 { paper = v; break } // median: most of a signature photo is paper
            }
            // Ink level: the darkest ~0.5% of pixels (robust to a few noise specks).
            acc = 0
            var ink = 0
            for v in 0...255 {
                acc += hist[v]
                if acc >= max(1, w * h / 200) { ink = v; break }
            }
            // Fully opaque from ink up to 45% of the way to paper; anti-aliased edge from 45% to 85%.
            // A narrow ramp keeps strokes solid and edges crisp (a wide one makes ink semi-transparent = soft).
            let range = Double(max(paper - ink, 40))
            let lo = Double(ink) + 0.45 * range, hi = Double(ink) + 0.85 * range
            for i in stride(from: 0, to: px.count, by: 4) {
                let r = Double(px[i]), g = Double(px[i + 1]), b = Double(px[i + 2])
                let luma = 0.299 * r + 0.587 * g + 0.114 * b
                let a = min(1, max(0, (hi - luma) / (hi - lo)))
                // Remove the paper's contribution from the edge color, then premultiply.
                let un = { (c: Double) -> UInt8 in
                    guard a > 0 else { return 0 }
                    let ink = (c - (1 - a) * Double(paper)) / a
                    return UInt8(min(255, max(0, ink)) * a)
                }
                px[i] = un(r); px[i + 1] = un(g); px[i + 2] = un(b); px[i + 3] = UInt8(a * 255)
            }
        }

        // Crop to visible ink, with a small pad.
        var minX = w, minY = h, maxX = -1, maxY = -1
        for y in 0..<h {
            for x in 0..<w where px[(y * w + x) * 4 + 3] > 20 {
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard let full = ctx.makeImage() else { return nil }
        guard maxX >= minX else { return full }
        let pad = max(4, (maxX - minX) / 40)
        let rect = CGRect(x: max(0, minX - pad), y: max(0, minY - pad),
                          width: min(w, maxX + pad + 1) - max(0, minX - pad),
                          height: min(h, maxY + pad + 1) - max(0, minY - pad))
        return full.cropping(to: rect) ?? full
    }
}

// MARK: - Placement

/// A signature placed on a page. `rect` is in the page's (unrotated) PDF coordinate space.
struct Placement: Identifiable {
    let id = UUID()
    var pageIndex: Int
    var rect: CGRect
    var image: CGImage
}

/// Draws `image` inside `rect` (page space) so it looks upright on a page displayed with `rotation`.
func drawUpright(_ image: CGImage, in rect: CGRect, pageRotation: Int, context ctx: CGContext) {
    let rot = ((pageRotation % 360) + 360) % 360
    ctx.saveGState()
    ctx.translateBy(x: rect.midX, y: rect.midY)
    ctx.rotate(by: CGFloat(rot) * .pi / 180) // undo the clockwise display rotation
    let size = rot % 180 == 0 ? rect.size : CGSize(width: rect.height, height: rect.width)
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height))
    ctx.restoreGState()
}

/// A signature placed in the editor (holds image + page-space bounds).
/// In the editor it draws nothing itself: PDFKit renders annotation drawing into low-resolution tiles
/// (about 1–2 px per point even when zoomed to 3×), which makes the signature look blurry. The editor
/// paints signatures in its own overlay at full screen resolution instead (`SignatureOverlay`).
/// When saved in Editable mode (`renderInPDF`), it draws the image so PDFKit writes it as the appearance.
final class SignatureAnnotation: PDFAnnotation {
    var image: CGImage?
    var renderInPDF = false

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        guard renderInPDF, let image, let page else { return }
        drawUpright(image, in: bounds, pageRotation: page.rotation, context: context)
    }
}

// MARK: - Saving

/// Page that draws signatures on top of its own content. Used only while writing a flattened copy.
/// PDFKit instantiates this class through a private initializer, so Swift stored properties would never be
/// initialized; the stamps live in a side table keyed by page identity instead.
final class SignedPage: PDFPage {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var table: [ObjectIdentifier: [(CGImage, CGRect)]] = [:]

    func addStamp(_ image: CGImage, _ rect: CGRect) {
        Self.lock.withLock { Self.table[ObjectIdentifier(self), default: []].append((image, rect)) }
    }

    func clearStamps() {
        _ = Self.lock.withLock { Self.table.removeValue(forKey: ObjectIdentifier(self)) }
    }

    override func draw(with box: PDFDisplayBox, to context: CGContext) {
        super.draw(with: box, to: context)
        let stamps = Self.lock.withLock { Self.table[ObjectIdentifier(self)] ?? [] }
        for (image, rect) in stamps { drawUpright(image, in: rect, pageRotation: rotation, context: context) }
    }
}

private final class SignedPageDelegate: NSObject, PDFDocumentDelegate {
    func classForPage() -> AnyClass { SignedPage.self }
}

enum PDFSigner {
    enum SignError: LocalizedError {
        case unreadable, locked, writeFailed
        var errorDescription: String? {
            switch self {
            case .unreadable: return "Could not read the PDF."
            case .locked: return "This PDF is password-protected. Unlock it first."
            case .writeFailed: return "Could not save the signed PDF."
            }
        }
    }

    /// Writes the original PDF with signatures added. Page content stays vector (text remains real,
    /// selectable text); nothing is rasterized or re-encoded.
    /// - flatten: true burns signatures into the page (can't be moved or deleted later; form fields and
    ///   other annotations are flattened too). false adds them as stamp annotations and keeps everything else.
    static func sign(_ source: Data, placements: [Placement], flatten: Bool) throws -> Data {
        let delegate = SignedPageDelegate()
        guard let doc = PDFDocument(data: source) else { throw SignError.unreadable }
        guard !doc.isLocked else { throw SignError.locked }
        if flatten { doc.delegate = delegate } // must be set before any page is touched

        var signedPages: [SignedPage] = []
        defer { signedPages.forEach { $0.clearStamps() } }
        for p in placements {
            guard let page = doc.page(at: p.pageIndex) else { continue }
            if flatten {
                guard let sp = page as? SignedPage else { throw SignError.writeFailed }
                sp.addStamp(p.image, p.rect)
                signedPages.append(sp)
            } else {
                let a = SignatureAnnotation(bounds: p.rect, forType: .stamp, withProperties: nil)
                a.image = p.image
                a.renderInPDF = true
                a.userName = "Signature" // otherwise PDFKit writes the macOS account's full name
                page.addAnnotation(a)
            }
        }
        let options: [PDFDocumentWriteOption: Any] = flatten ? [.burnInAnnotationsOption: true] : [:]
        guard let data = withExtendedLifetime(delegate, { doc.dataRepresentation(options: options) })
        else { throw SignError.writeFailed }
        return data
    }
}
