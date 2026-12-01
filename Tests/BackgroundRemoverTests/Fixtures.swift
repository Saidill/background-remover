import AppKit
import CoreText
import PDFKit

/// Builds small PDFs in memory for tests.
enum Fixture {
    /// `count` pages, each with the text "MARKER-<n>" (1-based) near the top-left.
    /// `image` adds a large noisy photo-like image to every page (so compression has something to do).
    /// `vectors` adds that many random line segments per page (a graphics-heavy page, like a CAD plan or map).
    static func pdf(pages count: Int, size: CGSize = CGSize(width: 612, height: 792), image: Bool = false,
                    vectors: Int = 0) -> Data {
        let data = NSMutableData()
        var box = CGRect(origin: .zero, size: size)
        let ctx = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, nil)!
        let photo = image ? noisyImage(side: 1600) : nil
        for n in 1...count {
            ctx.beginPDFPage(nil)
            let line = CTLineCreateWithAttributedString(NSAttributedString(
                string: "MARKER-\(n)", attributes: [.font: NSFont.systemFont(ofSize: 20)]))
            ctx.textPosition = CGPoint(x: 60, y: size.height - 80)
            CTLineDraw(line, ctx)
            if let photo { ctx.draw(photo, in: CGRect(x: 60, y: 60, width: 420, height: 420)) }
            var seed: UInt32 = UInt32(n)
            func next() -> CGFloat {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                return CGFloat(seed >> 8) / CGFloat(1 << 24)
            }
            for _ in 0..<vectors {
                ctx.setStrokeColor(CGColor(srgbRed: next(), green: next(), blue: next(), alpha: 1))
                ctx.move(to: CGPoint(x: next() * size.width, y: next() * size.height))
                ctx.addLine(to: CGPoint(x: next() * size.width, y: next() * size.height))
                ctx.strokePath()
            }
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return data as Data
    }

    static func noisyImage(side: Int) -> CGImage {
        var px = [UInt8](repeating: 255, count: side * side * 4)
        var seed: UInt32 = 12345
        for y in 0..<side {
            for x in 0..<side {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                let i = (y * side + x) * 4
                px[i] = UInt8(truncatingIfNeeded: x / 3)
                px[i + 1] = UInt8(truncatingIfNeeded: y / 4)
                px[i + 2] = UInt8(truncatingIfNeeded: Int(seed >> 27) + (x + y) / 16)
            }
        }
        let ctx = CGContext(data: &px, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return ctx.makeImage()!
    }

    /// The MARKER number on each page, in page order (nil when a page has none).
    static func markers(_ data: Data) -> [Int?] {
        guard let doc = PDFDocument(data: data) else { return [] }
        return (0..<doc.pageCount).map { i in
            guard let s = doc.page(at: i)?.string, let r = s.range(of: #"MARKER-(\d+)"#, options: .regularExpression)
            else { return nil }
            return Int(s[r].dropFirst("MARKER-".count))
        }
    }

    static func text(_ data: Data, page: Int) -> String {
        PDFDocument(data: data)?.page(at: page)?.string ?? ""
    }

    /// Bounds (page space) of the first occurrence of `text` on `page`.
    static func bounds(of text: String, in data: Data, page: Int) -> CGRect? {
        guard let doc = PDFDocument(data: data), let p = doc.page(at: page) else { return nil }
        return doc.findString(text, withOptions: []).first { $0.pages.contains(p) }?.bounds(for: p)
    }

    /// Three blank pages and one bookmark, "Chapter", pointing at page 3. Written by hand because PDFKit
    /// doesn't save an outline built in code.
    static func pdfWithOutline() -> Data {
        """
        %PDF-1.4
        1 0 obj << /Type /Catalog /Pages 2 0 R /Outlines 6 0 R >> endobj
        2 0 obj << /Type /Pages /Kids [3 0 R 4 0 R 5 0 R] /Count 3 >> endobj
        3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >> endobj
        4 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >> endobj
        5 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >> endobj
        6 0 obj << /Type /Outlines /First 7 0 R /Last 7 0 R /Count 1 >> endobj
        7 0 obj << /Title (Chapter) /Parent 6 0 R /Dest [5 0 R /XYZ 0 792 0] >> endobj
        trailer << /Root 1 0 R /Size 8 >>
        %%EOF
        """.data(using: .ascii)!
    }

    /// Same PDF with page `index` rotated by `degrees`.
    static func rotating(_ data: Data, page index: Int, by degrees: Int) -> Data {
        let doc = PDFDocument(data: data)!
        doc.page(at: index)!.rotation = degrees
        return doc.dataRepresentation()!
    }
}
