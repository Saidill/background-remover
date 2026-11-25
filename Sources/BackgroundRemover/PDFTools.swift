import AppKit
import CoreText
import PDFKit
import Quartz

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

    /// JPEG quality, target image resolution (DPI) and longest image side (px).
    var settings: (quality: Double, dpi: Int, maxPixels: Int) {
        switch self {
        case .low: return (0.8, 200, 3000)
        case .recommended: return (0.65, 144, 2400)
        case .extreme: return (0.4, 96, 1200)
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

    /// Re-encodes images as JPEG at a lower resolution (Quartz filter). Text and vector art are untouched.
    /// Returns the original bytes when the result wouldn't be smaller (e.g. a text-only PDF).
    static func compress(_ data: Data, level: CompressLevel) throws -> Data {
        let doc = try open(data)
        let s = level.settings
        let props: [String: Any] = [
            "Domains": ["Applications": true, "Printing": true],
            "FilterData": ["ColorSettings": ["ImageSettings": [
                "Compression Quality": s.quality,
                "ImageCompression": "ImageJPEGCompress",
                "ImageScaleSettings": ["ImageResolution": s.dpi, "ImageScaleInterpolate": true,
                                       "ImageSizeMax": s.maxPixels, "ImageSizeMin": 0],
            ]]],
            "FilterType": 1,
            "Name": "Cutout \(level.rawValue)",
        ]
        guard let filter = QuartzFilter(properties: props) else { throw PDFToolError.writeFailed }
        // PDFKit applies a Quartz filter only when writing to a file.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cutout-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard doc.write(to: tmp, withOptions: [PDFDocumentWriteOption(rawValue: "QuartzFilter"): filter]),
              let out = try? Data(contentsOf: tmp), PDFDocument(data: out)?.pageCount == doc.pageCount
        else { throw PDFToolError.writeFailed }
        return out.count < data.count ? out : data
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
