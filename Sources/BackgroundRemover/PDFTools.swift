import AppKit
import CoreText
import PDFKit
import Quartz
import UniformTypeIdentifiers

// PDF page tools (organize, split, compress, protect, unlock, page numbers, watermark).
// Every function takes the PDF's bytes and returns new bytes, so callers can run them off the main thread:
// each call makes its own PDFDocument (PDFKit documents aren't safe to share across threads).
// Page content is never rasterized: text stays real, selectable text.

enum PDFToolError: LocalizedError, Equatable {
    case unreadable
    case locked
    case wrongPassword
    case notProtected
    case noPages
    case emptyPassword
    case writeFailed

    var errorDescription: String? {
        switch self {
        case .unreadable: return "Could not read the PDF."
        case .locked: return "This PDF is password-protected. Unlock it first."
        case .wrongPassword: return "That password is not correct."
        case .notProtected: return "This PDF is not password-protected."
        case .noPages: return "No pages selected."
        case .emptyPassword: return "Enter a password."
        case .writeFailed: return "Could not save the PDF."
        }
    }
}

// MARK: - Options

/// One output page of Organize: which source page (0-based) and its extra clockwise rotation.
struct PageEdit: Equatable, Sendable {
    var source: Int
    var rotation = 0 // added to the page's own rotation; multiple of 90
}

enum SplitMode: String, CaseIterable, Identifiable, Sendable {
    case everyPage = "Every page"
    case everyN = "Every N"
    case ranges = "Ranges"
    case extract = "Extract"
    var id: String { rawValue }
}

enum CompressLevel: String, CaseIterable, Identifiable, Sendable {
    case low = "Light"
    case recommended = "Recommended"
    case extreme = "Extreme"
    var id: String { rawValue }

    var settings: CompressSettings {
        switch self {
        case .low: return CompressSettings(dpi: 200, quality: 0.8, maxPixels: 3000)
        case .recommended: return CompressSettings(dpi: 144, quality: 0.65, maxPixels: 2400)
        case .extreme: return CompressSettings(dpi: 96, quality: 0.4, maxPixels: 1200)
        }
    }

    var note: String {
        switch self {
        case .low: return "Images re-encoded at high quality, up to 200 DPI. Best for print."
        case .recommended: return "Good quality at 144 DPI. Best for screens and email."
        case .extreme: return "Smallest file: 96 DPI, stronger JPEG. Photos look softer."
        }
    }
}

/// How to shrink a PDF.
struct CompressSettings: Hashable, Sendable {
    enum Method: String, CaseIterable, Identifiable, Sendable {
        /// Re-encode the embedded images only. Text, fonts and vector art stay as they are.
        case images = "Keep text"
        /// Render each whole page to one JPEG. Strongest for scans and graphics-heavy pages,
        /// but text is no longer selectable and links/form fields are dropped.
        case pageImages = "Page images"
        var id: String { rawValue }
    }

    var method = Method.images
    var dpi = 144              // image resolution (images) or page resolution (pageImages)
    var quality = 0.65         // JPEG quality 0…1
    var maxPixels = 0          // longest image side for `.images`; 0 = no limit
    var grayscale = false      // `.pageImages` only (the system gray filter makes image-mode files larger)

    init(method: Method = .images, dpi: Int = 144, quality: Double = 0.65, maxPixels: Int = 0, grayscale: Bool = false) {
        self.method = method
        self.dpi = dpi
        self.quality = quality
        self.maxPixels = maxPixels
        self.grayscale = grayscale
    }

    var summary: String {
        let q = "\(Int((quality * 100).rounded()))% JPEG"
        switch method {
        case .images: return "\(dpi) DPI images · \(q) · text kept"
        case .pageImages: return "\(dpi) DPI page images · \(q)\(grayscale ? " · gray" : "")"
        }
    }
}

/// What the Compress tool should do: a preset, the best quality that fits under a size, or custom settings.
enum CompressRequest: Hashable, Sendable {
    case level(CompressLevel)
    /// Highest quality whose file is at most `bytes`. Tries keeping text first; page images only when allowed.
    case target(bytes: Int, allowPageImages: Bool, grayscale: Bool)
    case custom(CompressSettings)
}

struct CompressResult: Sendable {
    let data: Data
    /// The settings that produced `data`; nil when the original was kept (it was already small enough).
    let settings: CompressSettings?
    /// For a target: whether `data` is within it. Always true otherwise.
    let fits: Bool
}

/// Parses "500KB", "1.5 MB", "200k", "2m" or a plain number of kilobytes. nil when invalid.
func parseByteSize(_ text: String) -> Int? {
    let t = text.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: " ", with: "")
    let units: [(String, Double)] = [("mb", 1_048_576), ("m", 1_048_576), ("kb", 1024), ("k", 1024), ("b", 1)]
    for (suffix, scale) in units where t.hasSuffix(suffix) {
        guard let v = Double(t.dropLast(suffix.count)), v > 0 else { return nil }
        return Int(v * scale)
    }
    guard let v = Double(t), v > 0 else { return nil }
    return Int(v * 1024)
}

enum NumberPosition: String, CaseIterable, Identifiable, Sendable {
    case topLeft, top, topRight, bottomLeft, bottom, bottomRight
    var id: String { rawValue }

    /// Horizontal anchor (0 left, 0.5 center, 1 right) and whether it sits at the top edge.
    var anchor: (x: CGFloat, top: Bool) {
        switch self {
        case .topLeft: return (0, true)
        case .top: return (0.5, true)
        case .topRight: return (1, true)
        case .bottomLeft: return (0, false)
        case .bottom: return (0.5, false)
        case .bottomRight: return (1, false)
        }
    }

    /// CLI spelling, e.g. "bottom-right".
    var cliName: String {
        switch self {
        case .topLeft: return "top-left"
        case .top: return "top"
        case .topRight: return "top-right"
        case .bottomLeft: return "bottom-left"
        case .bottom: return "bottom"
        case .bottomRight: return "bottom-right"
        }
    }
}

enum NumberFormat: String, CaseIterable, Identifiable, Sendable {
    case plain = "1"
    case slash = "1 / N"
    case pageOf = "Page 1 of N"
    var id: String { rawValue }

    func text(_ n: Int, of total: Int) -> String {
        switch self {
        case .plain: return "\(n)"
        case .slash: return "\(n) / \(total)"
        case .pageOf: return "Page \(n) of \(total)"
        }
    }
}

struct PageNumberStyle: Equatable, Sendable {
    var position = NumberPosition.bottom
    var format = NumberFormat.plain
    var startAt = 1
    var fontSize: CGFloat = 11
    var margin: CGFloat = 28 // points from the page edge to the text
    var gray: CGFloat = 0    // 0 black … 1 white
}

// MARK: - Tools

enum PDFTools {
    /// Opens a PDF; throws `.locked` when it needs a password that wasn't given (or `.wrongPassword`).
    static func open(_ data: Data, password: String? = nil) throws -> PDFDocument {
        guard let doc = PDFDocument(data: data) else { throw PDFToolError.unreadable }
        if doc.isLocked {
            guard let password, !password.isEmpty else { throw PDFToolError.locked }
            guard doc.unlock(withPassword: password) else { throw PDFToolError.wrongPassword }
        }
        return doc
    }

    static func pageCount(_ data: Data) -> Int { PDFDocument(data: data)?.pageCount ?? 0 }

    private static func output(_ doc: PDFDocument, options: [PDFDocumentWriteOption: Any] = [:]) throws -> Data {
        guard let data = doc.dataRepresentation(options: options) else { throw PDFToolError.writeFailed }
        return data
    }

    private static func normalized(_ degrees: Int) -> Int { ((degrees % 360) + 360) % 360 }

    // MARK: Organize

    /// Reorders, rotates and drops pages. `pages` lists the output pages in order; source pages not listed
    /// are removed. Done in place, so bookmarks, links and metadata of the pages kept stay intact.
    static func organize(_ data: Data, pages edits: [PageEdit]) throws -> Data {
        let doc = try open(data)
        guard !edits.isEmpty else { throw PDFToolError.noPages }
        let original = (0..<doc.pageCount).compactMap { doc.page(at: $0) }
        guard edits.allSatisfy({ original.indices.contains($0.source) }),
              Set(edits.map(\.source)).count == edits.count else { throw PDFToolError.noPages }
        for i in stride(from: doc.pageCount - 1, through: 0, by: -1) { doc.removePage(at: i) }
        for (i, edit) in edits.enumerated() {
            let page = original[edit.source]
            page.rotation = normalized(page.rotation + edit.rotation)
            doc.insert(page, at: i)
        }
        return try output(doc)
    }

    // MARK: Split

    /// A new PDF made of copies of `pages` (0-based, in order).
    static func extract(_ data: Data, pages: [Int]) throws -> Data {
        let doc = try open(data)
        return try extract(doc, pages: pages)
    }

    private static func extract(_ doc: PDFDocument, pages: [Int]) throws -> Data {
        guard !pages.isEmpty else { throw PDFToolError.noPages }
        let out = PDFDocument()
        for (i, p) in pages.enumerated() {
            guard let page = doc.page(at: p)?.copy() as? PDFPage else { throw PDFToolError.noPages }
            out.insert(page, at: i)
        }
        if var attrs = doc.documentAttributes {
            attrs.removeValue(forKey: PDFDocumentAttribute.titleAttribute) // the title described the whole file
            out.documentAttributes = attrs
        }
        return try output(out)
    }

    /// One PDF per group of pages.
    static func split(_ data: Data, groups: [[Int]]) throws -> [Data] {
        let doc = try open(data)
        guard !groups.isEmpty else { throw PDFToolError.noPages }
        return try groups.map { try extract(doc, pages: $0) }
    }

    /// Page groups for a split. `text` is the range list for `.ranges` ("1-3, 4-6, 9": one file per item) and
    /// `.extract` (all selected pages into one file); `n` is the chunk size for `.everyN`. nil = invalid.
    static func splitGroups(_ mode: SplitMode, pageCount: Int, text: String = "", n: Int = 1) -> [[Int]]? {
        guard pageCount > 0 else { return nil }
        switch mode {
        case .everyPage:
            return (0..<pageCount).map { [$0] }
        case .everyN:
            guard n >= 1 else { return nil }
            return stride(from: 0, to: pageCount, by: n).map { Array($0..<min($0 + n, pageCount)) }
        case .extract:
            guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return parsePageRange(text, pageCount: pageCount).map { [$0] }
        case .ranges:
            let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard !parts.isEmpty else { return nil }
            var groups: [[Int]] = []
            for part in parts {
                guard !part.isEmpty, let pages = parsePageRange(part, pageCount: pageCount) else { return nil }
                groups.append(pages)
            }
            return groups
        }
    }

    // MARK: Compress

    /// Preset compression. Returns the original bytes when the result wouldn't be smaller (e.g. a text-only PDF).
    static func compress(_ data: Data, level: CompressLevel) throws -> Data {
        try compress(data, settings: level.settings)
    }

    /// Compresses with explicit settings; never returns something larger than the original.
    static func compress(_ data: Data, settings: CompressSettings) throws -> Data {
        let out = try compressed(data, settings)
        return out.count < data.count ? out : data
    }

    static func compress(_ data: Data, _ request: CompressRequest) throws -> CompressResult {
        switch request {
        case .level(let level):
            let out = try compress(data, level: level)
            return CompressResult(data: out, settings: out == data ? nil : level.settings, fits: true)
        case .custom(let settings):
            let out = try compress(data, settings: settings)
            return CompressResult(data: out, settings: out == data ? nil : settings, fits: true)
        case .target(let bytes, let allowPageImages, let grayscale):
            return try compress(data, fitting: bytes, allowPageImages: allowPageImages, grayscale: grayscale)
        }
    }

    /// Quality steps from best to smallest, for fitting under a size.
    static let imageLadder: [CompressSettings] = [
        (220, 0.85), (200, 0.8), (170, 0.75), (144, 0.65), (120, 0.55), (100, 0.45),
        (90, 0.4), (80, 0.35), (72, 0.3), (60, 0.25), (50, 0.2),
    ].map { CompressSettings(method: .images, dpi: $0.0, quality: $0.1) }

    static func pageLadder(grayscale: Bool) -> [CompressSettings] {
        [(150, 0.7), (130, 0.6), (110, 0.5), (96, 0.45), (80, 0.4), (72, 0.35), (60, 0.3), (50, 0.25), (40, 0.2)]
            .map { CompressSettings(method: .pageImages, dpi: $0.0, quality: $0.1, grayscale: grayscale) }
    }

    /// The highest-quality result that is at most `maxBytes`. Keeping text is tried first; whole-page images
    /// only when allowed and needed. When nothing fits, returns the smallest result with `fits == false`.
    static func compress(_ data: Data, fitting maxBytes: Int, allowPageImages: Bool,
                         grayscale: Bool = false) throws -> CompressResult {
        _ = try open(data)
        if data.count <= maxBytes { return CompressResult(data: data, settings: nil, fits: true) }
        var smallest: (Data, CompressSettings)?
        func consider(_ out: Data, _ s: CompressSettings) {
            if smallest == nil || out.count < smallest!.0.count { smallest = (out, s) }
        }
        // Sizes fall (almost) monotonically along a ladder, so binary-search the first step that fits.
        func search(_ ladder: [CompressSettings]) throws -> (Data, CompressSettings)? {
            var lo = 0, hi = ladder.count - 1
            var best: (Data, CompressSettings)?
            while lo <= hi {
                let mid = (lo + hi) / 2
                let out = try compressed(data, ladder[mid])
                consider(out, ladder[mid])
                if out.count <= maxBytes { best = (out, ladder[mid]); hi = mid - 1 } else { lo = mid + 1 }
            }
            return best
        }
        if let (out, s) = try search(imageLadder) { return CompressResult(data: out, settings: s, fits: true) }
        if allowPageImages, let (out, s) = try search(pageLadder(grayscale: grayscale)) {
            return CompressResult(data: out, settings: s, fits: true)
        }
        guard let (out, s) = smallest, out.count < data.count else {
            return CompressResult(data: data, settings: nil, fits: false)
        }
        return CompressResult(data: out, settings: s, fits: false)
    }

    /// Raw compression (may be larger than the input).
    private static func compressed(_ data: Data, _ s: CompressSettings) throws -> Data {
        switch s.method {
        case .images: return try reencodeImages(data, s)
        case .pageImages: return try pageImages(data, s)
        }
    }

    /// Re-encodes images as JPEG at a lower resolution (Quartz filter). Text and vector art are untouched.
    private static func reencodeImages(_ data: Data, _ s: CompressSettings) throws -> Data {
        let doc = try open(data)
        let props: [String: Any] = [
            "Domains": ["Applications": true, "Printing": true],
            "FilterData": ["ColorSettings": ["ImageSettings": [
                "Compression Quality": s.quality,
                "ImageCompression": "ImageJPEGCompress",
                "ImageScaleSettings": ["ImageResolution": s.dpi, "ImageScaleInterpolate": true,
                                       "ImageSizeMax": s.maxPixels, "ImageSizeMin": 0],
            ]]],
            "FilterType": 1,
            "Name": "Cutout compress",
        ]
        guard let filter = QuartzFilter(properties: props) else { throw PDFToolError.writeFailed }
        // PDFKit applies a Quartz filter only when writing to a file.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cutout-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard doc.write(to: tmp, withOptions: [PDFDocumentWriteOption(rawValue: "QuartzFilter"): filter]),
              let out = try? Data(contentsOf: tmp), PDFDocument(data: out)?.pageCount == doc.pageCount
        else { throw PDFToolError.writeFailed }
        return out
    }

    /// Renders every page (upright, white background) to one JPEG and makes a new PDF of those pages,
    /// each the same size in points as the page it replaces.
    private static func pageImages(_ data: Data, _ s: CompressSettings) throws -> Data {
        let doc = try open(data)
        guard let cg = doc.documentRef, cg.numberOfPages > 0 else { throw PDFToolError.noPages }
        let out = NSMutableData()
        var first = CGRect.zero
        guard let consumer = CGDataConsumer(data: out),
              let ctx = CGContext(consumer: consumer, mediaBox: &first,
                                  [kCGPDFContextCreator: "Cutout"] as CFDictionary)
        else { throw PDFToolError.writeFailed }
        let space = s.grayscale ? CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)!
                                : CGColorSpace(name: CGColorSpace.sRGB)!
        for n in 1...cg.numberOfPages {
            guard let page = cg.page(at: n) else { throw PDFToolError.writeFailed }
            let job = PageJob(page: page, rotation: 0, size: .original, orientation: .auto, margin: .none)
            let size = job.pageSize
            let scale = CGFloat(s.dpi) / 72
            let w = max(1, Int((size.width * scale).rounded())), h = max(1, Int((size.height * scale).rounded()))
            guard let bitmap = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: space,
                                         bitmapInfo: (s.grayscale ? CGImageAlphaInfo.none : .noneSkipLast).rawValue)
            else { throw PDFToolError.writeFailed }
            bitmap.setFillColor(CGColor(gray: 1, alpha: 1))
            bitmap.fill(CGRect(x: 0, y: 0, width: w, height: h))
            bitmap.interpolationQuality = .high
            bitmap.scaleBy(x: CGFloat(w) / size.width, y: CGFloat(h) / size.height)
            job.draw(in: bitmap)
            guard let raster = bitmap.makeImage() else { throw PDFToolError.writeFailed }

            // Encode to JPEG and draw the decoded-from-JPEG image, so the PDF embeds the JPEG bytes as-is.
            let jpeg = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil)
            else { throw PDFToolError.writeFailed }
            CGImageDestinationAddImage(dest, raster, [kCGImageDestinationLossyCompressionQuality: s.quality] as CFDictionary)
            guard CGImageDestinationFinalize(dest),
                  let src = CGImageSourceCreateWithData(jpeg, nil),
                  let image = CGImageSourceCreateImageAtIndex(src, 0, nil)
            else { throw PDFToolError.writeFailed }

            var box = CGRect(origin: .zero, size: size)
            let boxData = Data(bytes: &box, count: MemoryLayout<CGRect>.size) as CFData
            ctx.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
            ctx.interpolationQuality = .high
            ctx.draw(image, in: box)
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return out as Data
    }

    // MARK: Protect / unlock

    /// Encrypts with an open password. When printing or copying is not allowed, those restrictions are locked
    /// with a random owner password (so the open password alone can't lift them).
    static func protect(_ data: Data, password: String, allowPrinting: Bool = true, allowCopying: Bool = true) throws -> Data {
        guard !password.isEmpty else { throw PDFToolError.emptyPassword }
        let doc = try open(data)
        let restricted = !allowPrinting || !allowCopying
        var options: [PDFDocumentWriteOption: Any] = [
            .userPasswordOption: password,
            .ownerPasswordOption: restricted ? UUID().uuidString : password,
        ]
        if restricted {
            // PDFAccessPermissions is a bitmask declared as a plain enum, so combine raw values.
            var granted: [PDFAccessPermissions] = [.allowsCommenting, .allowsFormFieldEntry, .allowsDocumentChanges,
                                                   .allowsDocumentAssembly, .allowsContentAccessibility]
            if allowPrinting { granted += [.allowsLowQualityPrinting, .allowsHighQualityPrinting] }
            if allowCopying { granted.append(.allowsContentCopying) }
            options[.accessPermissionsOption] = granted.reduce(0) { $0 | $1.rawValue }
        }
        return try output(doc, options: options)
    }

    /// Whether the PDF has encryption at all (an open password or only permission restrictions).
    static func isProtected(_ data: Data) -> Bool { PDFDocument(data: data)?.isEncrypted ?? false }

    /// Whether the PDF needs a password to open.
    static func needsPassword(_ data: Data) -> Bool { PDFDocument(data: data)?.isLocked ?? false }

    /// Removes the password and any permission restrictions. PDFKit keeps the encryption when re-saving a
    /// document it opened, so the pages are copied into a fresh document.
    static func unlock(_ data: Data, password: String?) throws -> Data {
        let doc = try open(data, password: password)
        guard doc.isEncrypted else { throw PDFToolError.notProtected }
        let out = PDFDocument()
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i)?.copy() as? PDFPage else { throw PDFToolError.writeFailed }
            out.insert(page, at: i)
        }
        out.documentAttributes = doc.documentAttributes
        return try output(out)
    }

    // MARK: Page numbers & watermark

    /// Adds page numbers to `pages` (0-based; nil = all). Numbering counts only the numbered pages, starting
    /// at `style.startAt`, so skipping a cover page makes the next page "1".
    static func addPageNumbers(_ data: Data, style: PageNumberStyle, pages: [Int]? = nil) throws -> Data {
        try stamp(data, pages: pages) { ctx, size, index, order, total in
            drawPageNumber(style, number: style.startAt + order, total: total + style.startAt - 1,
                           in: ctx, size: size)
        }
    }

    /// Stamps a text watermark (vector text) on `pages` (0-based; nil = all). Sizes are relative to each page.
    static func addWatermark(_ data: Data, settings: WatermarkSettings, pages: [Int]? = nil) throws -> Data {
        var s = settings
        s.enabled = true
        guard s.isVisible else { throw PDFToolError.writeFailed }
        return try stamp(data, pages: pages) { ctx, size, _, _, _ in
            WatermarkRenderer.draw(s, in: ctx, size: size)
        }
    }

    /// Draws one page number in upright page space (`size` = the page as seen, in points).
    static func drawPageNumber(_ style: PageNumberStyle, number: Int, total: Int, in ctx: CGContext, size: CGSize) {
        let font = NSFont.monospacedDigitSystemFont(ofSize: style.fontSize, weight: .regular)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: style.gray, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: style.format.text(number, of: total), attributes: attrs))
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let (ax, top) = style.position.anchor
        let x = style.margin + ax * (size.width - 2 * style.margin) - ax * width
        let y = top ? size.height - style.margin - font.ascender : style.margin
        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    /// Overlay drawing for one page: context in upright page space, the page's upright size in points,
    /// its index, its position among the stamped pages, and how many pages are stamped.
    typealias Overlay = (CGContext, CGSize, Int, Int, Int) -> Void

    /// Draws `overlay` on top of each selected page's content. The original content stays vector; nothing
    /// else in the document changes (links, form fields and annotations are kept as they are).
    static func stamp(_ data: Data, pages: [Int]?, overlay: @escaping Overlay) throws -> Data {
        let delegate = OverlayPageDelegate()
        guard let doc = PDFDocument(data: data) else { throw PDFToolError.unreadable }
        guard !doc.isLocked else { throw PDFToolError.locked }
        doc.delegate = delegate // must be set before any page is touched
        let selected = pages ?? Array(0..<doc.pageCount)
        guard !selected.isEmpty else { throw PDFToolError.noPages }
        var stamped: [OverlayPage] = []
        defer { stamped.forEach { $0.clearOverlay() } }
        for (order, index) in selected.enumerated() {
            guard let page = doc.page(at: index) as? OverlayPage else { throw PDFToolError.writeFailed }
            let total = selected.count
            page.setOverlay { ctx, page in
                withUprightSpace(of: page, in: ctx) { size in overlay(ctx, size, index, order, total) }
            }
            stamped.append(page)
        }
        return try withExtendedLifetime(delegate) { try output(doc) }
    }

    /// Runs `body` with `ctx` transformed so (0,0) is the bottom-left of the page *as displayed* (its crop
    /// box after the page's rotation), passing that upright size.
    static func withUprightSpace(of page: PDFPage, in ctx: CGContext, _ body: (CGSize) -> Void) {
        let box = page.bounds(for: .cropBox)
        let rot = normalized(page.rotation)
        let size = rot % 180 == 0 ? box.size : CGSize(width: box.height, height: box.width)
        ctx.saveGState()
        ctx.translateBy(x: box.midX, y: box.midY)
        ctx.rotate(by: CGFloat(rot) * .pi / 180) // undo the clockwise display rotation
        ctx.translateBy(x: -size.width / 2, y: -size.height / 2)
        body(size)
        ctx.restoreGState()
    }
}

// MARK: - Overlay pages

/// Page that draws an overlay on top of its own content. Used only while writing a stamped copy.
/// PDFKit instantiates this class through a private initializer, so Swift stored properties would never be
/// initialized; overlays live in a side table keyed by page identity instead (same approach as `SignedPage`).
final class OverlayPage: PDFPage {
    typealias Draw = (CGContext, PDFPage) -> Void
    private static let lock = NSLock()
    nonisolated(unsafe) private static var table: [ObjectIdentifier: Draw] = [:]

    func setOverlay(_ draw: @escaping Draw) {
        Self.lock.withLock { Self.table[ObjectIdentifier(self)] = draw }
    }

    func clearOverlay() {
        _ = Self.lock.withLock { Self.table.removeValue(forKey: ObjectIdentifier(self)) }
    }

    override func draw(with box: PDFDisplayBox, to context: CGContext) {
        super.draw(with: box, to: context)
        if let draw = Self.lock.withLock({ Self.table[ObjectIdentifier(self)] }) { draw(context, self) }
    }
}

private final class OverlayPageDelegate: NSObject, PDFDocumentDelegate {
    func classForPage() -> AnyClass { OverlayPage.self }
}
