import AppKit
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import Vision

// MARK: - Formats

/// What a PDF can be converted to.
enum ConvertFormat: String, CaseIterable, Identifiable, Sendable {
    case jpg = "JPG"
    case png = "PNG"
    case tiff = "TIFF"
    case heic = "HEIC"
    case wordLayout = "Word"
    case wordText = "Word Text"
    case rtf = "RTF"
    case txt = "TXT"
    var id: String { rawValue }

    var fileExtension: String {
        switch self {
        case .jpg: return "jpg"
        case .png: return "png"
        case .tiff: return "tiff"
        case .heic: return "heic"
        case .wordLayout, .wordText: return "docx"
        case .rtf: return "rtf"
        case .txt: return "txt"
        }
    }

    /// Image formats write one file per page.
    var imageType: UTType? {
        switch self {
        case .jpg: return .jpeg
        case .png: return .png
        case .tiff: return .tiff
        case .heic: return .heic
        default: return nil
        }
    }

    var isImage: Bool { imageType != nil }
    /// Uses the resolution setting (images, and Word layout's page pictures).
    var usesDPI: Bool { isImage || self == .wordLayout }
    var isLossy: Bool { self == .jpg || self == .heic || self == .wordLayout }

    var note: String {
        switch self {
        case .jpg: return "One JPEG per page. Small files that open everywhere."
        case .png: return "One lossless PNG per page. Sharp text, larger files."
        case .tiff: return "One lossless TIFF per page. For print and archiving."
        case .heic: return "One HEIC per page. About half the size of JPEG."
        case .wordLayout: return "Looks exactly like the PDF: each page is placed as a picture. Text is not editable."
        case .wordText: return "Editable text with fonts and sizes. Scanned pages are read with on-device OCR. Layout is simplified."
        case .rtf: return "Editable rich text (fonts, sizes, page breaks). Opens in TextEdit, Pages and Word."
        case .txt: return "Plain text only. Scanned pages are read with on-device OCR."
        }
    }
}

// MARK: - Converter

enum PDFConverter {
    enum ConvertError: LocalizedError {
        case unreadable(String)
        case locked(String)
        case noPages
        case encodeFailed

        var errorDescription: String? {
            switch self {
            case .unreadable(let name): return "Could not read \(name)."
            case .locked(let name): return "\(name) is password-protected. Unlock it first."
            case .noPages: return "The PDF has no pages."
            case .encodeFailed: return "Could not encode the output."
            }
        }
    }

    struct Options: Sendable {
        var dpi: Double = 150
        var quality: Double = 0.85
        var ocr = true
    }

    /// One output file: its name suffix (for multi-file output) and bytes.
    struct Output {
        let suffix: String?
        let data: Data
    }

    static func open(_ url: URL) throws -> PDFDocument {
        guard let doc = PDFDocument(url: url) else { throw ConvertError.unreadable(url.lastPathComponent) }
        guard !doc.isLocked else { throw ConvertError.locked(url.lastPathComponent) }
        guard doc.pageCount > 0 else { throw ConvertError.noPages }
        return doc
    }

    /// Converts the given pages (0-based; nil = all). Image formats return one output per page.
    static func convert(_ doc: PDFDocument, to format: ConvertFormat, options: Options = .init(),
                        pages: [Int]? = nil, progress: ((Int, Int) -> Void)? = nil) throws -> [Output] {
        let indices = pages ?? Array(0..<doc.pageCount)
        guard !indices.isEmpty else { throw ConvertError.noPages }
        let digits = max(2, String(doc.pageCount).count)

        if let type = format.imageType {
            return try indices.enumerated().map { n, i in
                progress?(n, indices.count)
                guard let image = render(doc, page: i, dpi: options.dpi) else { throw ConvertError.encodeFailed }
                let data = try encodeImage(image, type: type, dpi: options.dpi, quality: options.quality)
                return Output(suffix: indices.count > 1 ? String(format: "%0\(digits)d", i + 1) : nil, data: data)
            }
        }

        switch format {
        case .wordLayout:
            var pagesOut: [DocxWriter.Page] = []
            for (n, i) in indices.enumerated() {
                progress?(n, indices.count)
                guard let image = render(doc, page: i, dpi: options.dpi) else { throw ConvertError.encodeFailed }
                let jpeg = try encodeImage(image, type: .jpeg, dpi: options.dpi, quality: options.quality)
                pagesOut.append(.init(size: pageSize(doc, page: i), jpeg: jpeg))
            }
            return [Output(suffix: nil, data: DocxWriter.layoutDocument(pagesOut))]

        case .wordText, .rtf:
            let text = attributedText(doc, pages: indices, ocr: options.ocr, progress: progress)
            let type: NSAttributedString.DocumentType = format == .rtf ? .rtf : .officeOpenXML
            let data = try text.data(from: NSRange(location: 0, length: text.length),
                                     documentAttributes: [.documentType: type])
            return [Output(suffix: nil, data: data)]

        case .txt:
            let text = attributedText(doc, pages: indices, ocr: options.ocr, progress: progress).string
                .replacingOccurrences(of: "\u{0C}", with: "\n\n")
            return [Output(suffix: nil, data: Data(text.utf8))]

        default:
            throw ConvertError.encodeFailed
        }
    }

    /// Upright page size in points (crop box, after the page's own rotation).
    static func pageSize(_ doc: PDFDocument, page i: Int) -> CGSize {
        guard let page = doc.page(at: i) else { return .zero }
        let b = page.bounds(for: .cropBox).size
        return page.rotation % 180 == 0 ? b : CGSize(width: b.height, height: b.width)
    }

    /// White-backed bitmap of an upright page at `dpi`.
    static func render(_ doc: PDFDocument, page i: Int, dpi: Double) -> CGImage? {
        guard let cg = doc.documentRef?.page(at: i + 1) else { return nil }
        let job = PageJob(page: cg, rotation: 0, size: .original, orientation: .auto, margin: .none)
        return job.thumbnail(scale: dpi / 72)
    }

    static func encodeImage(_ image: CGImage, type: UTType, dpi: Double, quality: Double) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)
        else { throw ConvertError.encodeFailed }
        var props: [CFString: Any] = [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi]
        if type == .jpeg || type == .heic { props[kCGImageDestinationLossyCompressionQuality] = quality }
        // Pages are opaque: drop alpha so PNG/TIFF don't carry a useless channel.
        let opaque = opaqueCopy(image) ?? image
        CGImageDestinationAddImage(dest, opaque, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ConvertError.encodeFailed }
        return data as Data
    }

    private static func opaqueCopy(_ image: CGImage) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage()
    }

    // MARK: Text

    /// Rich text of the pages, separated by page breaks (form feed → Word/RTF page break).
    /// Pages without a text layer (scans) are read with Vision OCR.
    static func attributedText(_ doc: PDFDocument, pages: [Int], ocr: Bool,
                               progress: ((Int, Int) -> Void)? = nil) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let body: [NSAttributedString.Key: Any] = [.font: NSFont(name: "Helvetica", size: 12) ?? NSFont.systemFont(ofSize: 12)]
        for (n, i) in pages.enumerated() {
            progress?(n, pages.count)
            if n > 0 { out.append(NSAttributedString(string: "\u{0C}", attributes: body)) }
            guard let page = doc.page(at: i) else { continue }
            if let text = page.attributedString,
               !text.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                out.append(normalizedFonts(text))
            } else if ocr, let image = render(doc, page: i, dpi: 200) {
                out.append(NSAttributedString(string: recognizeText(image), attributes: body))
            }
        }
        return out
    }

    /// Embedded PDF fonts are often subsets ("ABCDEF+Calibri") or private system names (".SFNS…").
    /// Map them to an installed font of the same family when possible so Word shows real font names.
    private static func normalizedFonts(_ text: NSAttributedString) -> NSAttributedString {
        let m = NSMutableAttributedString(attributedString: text)
        m.enumerateAttribute(.font, in: NSRange(location: 0, length: m.length)) { value, range, _ in
            guard let font = value as? NSFont else { return }
            var name = font.fontName
            if let plus = name.firstIndex(of: "+"), name.distance(from: name.startIndex, to: plus) == 6 {
                name = String(name[name.index(after: plus)...])
            }
            let replacement: NSFont
            if name.hasPrefix(".") {
                let traits = font.fontDescriptor.symbolicTraits
                let base = NSFont(name: "Helvetica", size: font.pointSize) ?? .systemFont(ofSize: font.pointSize)
                let desc = base.fontDescriptor.withSymbolicTraits(traits)
                replacement = NSFont(descriptor: desc, size: font.pointSize) ?? base
            } else {
                replacement = NSFont(name: name, size: font.pointSize) ?? font
            }
            m.addAttribute(.font, value: replacement, range: range)
        }
        return m
    }

    static func recognizeText(_ image: CGImage) -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        try? VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
}

// MARK: - Minimal .docx writer

/// Writes a Word document whose pages are full-bleed pictures (exact PDF look).
enum DocxWriter {
    struct Page {
        let size: CGSize // points
        let jpeg: Data
    }

    static func layoutDocument(_ pages: [Page]) -> Data {
        var zip = ZipWriter()
        zip.add("[Content_Types].xml", Data("""
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">\
            <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>\
            <Default Extension="xml" ContentType="application/xml"/>\
            <Default Extension="jpeg" ContentType="image/jpeg"/>\
            <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>\
            </Types>
            """.utf8))
        zip.add("_rels/.rels", Data("""
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
            <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>\
            </Relationships>
            """.utf8))

        var rels = ""
        var body = ""
        for (n, page) in pages.enumerated() {
            let id = n + 1
            zip.add("word/media/page\(id).jpeg", page.jpeg)
            rels += "<Relationship Id=\"rIdP\(id)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/image\" Target=\"media/page\(id).jpeg\"/>"
            let cx = Int((page.size.width * 12700).rounded()), cy = Int((page.size.height * 12700).rounded())
            let isLast = n == pages.count - 1
            body += "<w:p><w:pPr><w:spacing w:before=\"0\" w:after=\"0\" w:line=\"240\" w:lineRule=\"auto\"/>"
                + (isLast ? "" : sectPr(page.size)) + "</w:pPr><w:r><w:drawing>"
                + "<wp:anchor distT=\"0\" distB=\"0\" distL=\"0\" distR=\"0\" simplePos=\"0\" relativeHeight=\"\(id)\" "
                + "behindDoc=\"1\" locked=\"1\" layoutInCell=\"1\" allowOverlap=\"1\"><wp:simplePos x=\"0\" y=\"0\"/>"
                + "<wp:positionH relativeFrom=\"page\"><wp:posOffset>0</wp:posOffset></wp:positionH>"
                + "<wp:positionV relativeFrom=\"page\"><wp:posOffset>0</wp:posOffset></wp:positionV>"
                + "<wp:extent cx=\"\(cx)\" cy=\"\(cy)\"/><wp:effectExtent l=\"0\" t=\"0\" r=\"0\" b=\"0\"/><wp:wrapNone/>"
                + "<wp:docPr id=\"\(id)\" name=\"Page \(id)\"/><wp:cNvGraphicFramePr/>"
                + "<a:graphic><a:graphicData uri=\"http://schemas.openxmlformats.org/drawingml/2006/picture\">"
                + "<pic:pic><pic:nvPicPr><pic:cNvPr id=\"\(id)\" name=\"page\(id).jpeg\"/><pic:cNvPicPr/></pic:nvPicPr>"
                + "<pic:blipFill><a:blip r:embed=\"rIdP\(id)\"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill>"
                + "<pic:spPr><a:xfrm><a:off x=\"0\" y=\"0\"/><a:ext cx=\"\(cx)\" cy=\"\(cy)\"/></a:xfrm>"
                + "<a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom></pic:spPr></pic:pic></a:graphicData></a:graphic>"
                + "</wp:anchor></w:drawing></w:r></w:p>"
        }
        body += sectPr(pages.last?.size ?? CGSize(width: 595.28, height: 841.89))

        zip.add("word/_rels/document.xml.rels", Data("""
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\(rels)</Relationships>
            """.utf8))
        zip.add("word/document.xml", Data("""
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" \
            xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" \
            xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing" \
            xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" \
            xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture"><w:body>\(body)</w:body></w:document>
            """.utf8))
        return zip.finish()
    }

    /// Section = one page with the PDF page's size and no margins. Sizes are in twips (1/20 pt).
    private static func sectPr(_ size: CGSize) -> String {
        let w = Int((size.width * 20).rounded()), h = Int((size.height * 20).rounded())
        return "<w:sectPr><w:pgSz w:w=\"\(w)\" w:h=\"\(h)\"\(w > h ? " w:orient=\"landscape\"" : "")/>"
            + "<w:pgMar w:top=\"0\" w:right=\"0\" w:bottom=\"0\" w:left=\"0\" w:header=\"0\" w:footer=\"0\" w:gutter=\"0\"/>"
            + "</w:sectPr>"
    }
}

/// Uncompressed ("stored") zip archive — enough for .docx, whose bulk is already-compressed JPEGs.
struct ZipWriter {
    private var data = Data()
    private var central = Data()
    private var count: UInt16 = 0

    mutating func add(_ name: String, _ content: Data) {
        let nameData = Data(name.utf8)
        let crc = CRC32.checksum(content)
        let offset = UInt32(data.count)
        // Local file header
        data.append(le32(0x04034b50)); data.append(le16(20)); data.append(le16(0x0800)); data.append(le16(0))
        data.append(le16(0)); data.append(le16(0x21)) // time, date (1980-01-01)
        data.append(le32(crc)); data.append(le32(UInt32(content.count))); data.append(le32(UInt32(content.count)))
        data.append(le16(UInt16(nameData.count))); data.append(le16(0))
        data.append(nameData); data.append(content)
        // Central directory entry
        central.append(le32(0x02014b50)); central.append(le16(20)); central.append(le16(20)); central.append(le16(0x0800))
        central.append(le16(0)); central.append(le16(0)); central.append(le16(0x21))
        central.append(le32(crc)); central.append(le32(UInt32(content.count))); central.append(le32(UInt32(content.count)))
        central.append(le16(UInt16(nameData.count))); central.append(le16(0)); central.append(le16(0))
        central.append(le16(0)); central.append(le16(0)); central.append(le32(0)); central.append(le32(offset))
        central.append(nameData)
        count += 1
    }

    mutating func finish() -> Data {
        let cdOffset = UInt32(data.count)
        data.append(central)
        data.append(le32(0x06054b50)); data.append(le16(0)); data.append(le16(0))
        data.append(le16(count)); data.append(le16(count))
        data.append(le32(UInt32(central.count))); data.append(le32(cdOffset)); data.append(le16(0))
        return data
    }

    private func le16(_ v: UInt16) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    private func le32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
}

enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func checksum(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFFFFFF
        data.withUnsafeBytes { buf in
            for b in buf { c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        }
        return c ^ 0xFFFFFFFF
    }
}
