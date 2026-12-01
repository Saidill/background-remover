import PDFKit
import Testing
@testable import BackgroundRemover

@Suite("Organize")
struct OrganizeTests {
    @Test func reordersRotatesAndDrops() throws {
        let src = Fixture.pdf(pages: 4)
        let out = try PDFTools.organize(src, pages: [PageEdit(source: 3), PageEdit(source: 0, rotation: 90),
                                                     PageEdit(source: 2, rotation: 270)])
        #expect(Fixture.markers(out) == [4, 1, 3])
        let doc = try #require(PDFDocument(data: out))
        #expect(doc.page(at: 0)?.rotation == 0)
        #expect(doc.page(at: 1)?.rotation == 90)
        #expect(doc.page(at: 2)?.rotation == 270)
    }

    @Test func rotationAddsToExisting() throws {
        let src = Fixture.rotating(Fixture.pdf(pages: 1), page: 0, by: 270)
        let out = try PDFTools.organize(src, pages: [PageEdit(source: 0, rotation: 180)])
        #expect(PDFDocument(data: out)?.page(at: 0)?.rotation == 90)
    }

    @Test func rejectsEmptyDuplicateOrOutOfRange() {
        let src = Fixture.pdf(pages: 2)
        #expect(throws: PDFToolError.noPages) { try PDFTools.organize(src, pages: []) }
        #expect(throws: PDFToolError.noPages) { try PDFTools.organize(src, pages: [PageEdit(source: 2)]) }
        #expect(throws: PDFToolError.noPages) {
            try PDFTools.organize(src, pages: [PageEdit(source: 0), PageEdit(source: 0)])
        }
    }

    @Test func keepsOutline() throws {
        let src = Fixture.pdfWithOutline()
        let out = try PDFTools.organize(src, pages: [PageEdit(source: 2), PageEdit(source: 0)])
        let result = try #require(PDFDocument(data: out))
        let chapter = try #require(result.outlineRoot?.child(at: 0))
        #expect(chapter.label == "Chapter")
        #expect(chapter.destination?.page.map { result.index(for: $0) } == 0) // moved with its page
    }
}

@Suite("Split")
struct SplitTests {
    @Test func groupsForEachMode() {
        #expect(PDFTools.splitGroups(.everyPage, pageCount: 3) == [[0], [1], [2]])
        #expect(PDFTools.splitGroups(.everyN, pageCount: 5, n: 2) == [[0, 1], [2, 3], [4]])
        #expect(PDFTools.splitGroups(.everyN, pageCount: 5, n: 0) == nil)
        #expect(PDFTools.splitGroups(.ranges, pageCount: 9, text: "1-3, 4-6, 9") == [[0, 1, 2], [3, 4, 5], [8]])
        #expect(PDFTools.splitGroups(.ranges, pageCount: 9, text: "7-") == [[6, 7, 8]])
        #expect(PDFTools.splitGroups(.ranges, pageCount: 9, text: "1-3, 12") == nil)
        #expect(PDFTools.splitGroups(.ranges, pageCount: 9, text: "") == nil)
        #expect(PDFTools.splitGroups(.extract, pageCount: 9, text: "2, 5-6") == [[1, 4, 5]])
        #expect(PDFTools.splitGroups(.extract, pageCount: 9, text: " ") == nil)
        #expect(PDFTools.splitGroups(.everyPage, pageCount: 0) == nil)
    }

    @Test func splitsIntoFiles() throws {
        let src = Fixture.pdf(pages: 5)
        let groups = try #require(PDFTools.splitGroups(.ranges, pageCount: 5, text: "1-2, 4-5"))
        let files = try PDFTools.split(src, groups: groups)
        #expect(files.map(Fixture.markers) == [[1, 2], [4, 5]])
    }

    @Test func extractsPagesInOrder() throws {
        let out = try PDFTools.extract(Fixture.pdf(pages: 4), pages: [3, 1])
        #expect(Fixture.markers(out) == [4, 2])
    }

    @Test func lockedPDFIsRejected() throws {
        let locked = try PDFTools.protect(Fixture.pdf(pages: 2), password: "pw")
        #expect(throws: PDFToolError.locked) { try PDFTools.extract(locked, pages: [0]) }
    }
}

@Suite("Compress")
struct CompressTests {
    @Test func levelsShrinkInOrderAndKeepText() throws {
        let src = Fixture.pdf(pages: 2, image: true)
        let light = try PDFTools.compress(src, level: .low)
        let recommended = try PDFTools.compress(src, level: .recommended)
        let extreme = try PDFTools.compress(src, level: .extreme)
        #expect(light.count < src.count / 4)
        #expect(recommended.count < light.count)
        #expect(extreme.count < recommended.count)
        #expect(Fixture.markers(extreme) == [1, 2]) // still real text, not a picture of text
    }

    @Test func neverGrowsTheFile() throws {
        let src = Fixture.pdf(pages: 1) // text only: nothing to compress
        let out = try PDFTools.compress(src, level: .extreme)
        #expect(out.count <= src.count)
        #expect(Fixture.markers(out) == [1])
    }
}

@Suite("Reduce size")
struct ReduceSizeTests {
    @Test func parsesSizes() {
        #expect(parseByteSize("500KB") == 512_000)
        #expect(parseByteSize("1.5 MB") == 1_572_864)
        #expect(parseByteSize("200k") == 204_800)
        #expect(parseByteSize("2m") == 2_097_152)
        #expect(parseByteSize("300") == 307_200) // plain number = KB
        #expect(parseByteSize("") == nil)
        #expect(parseByteSize("0") == nil)
        #expect(parseByteSize("abc") == nil)
    }

    @Test func targetAboveSizeKeepsOriginal() throws {
        let src = Fixture.pdf(pages: 1)
        let r = try PDFTools.compress(src, fitting: src.count + 1, allowPageImages: true)
        #expect(r.data == src)
        #expect(r.settings == nil)
        #expect(r.fits)
    }

    @Test func fitsTargetKeepingText() throws {
        let src = Fixture.pdf(pages: 2, image: true)
        let light = try PDFTools.compress(src, level: .low)
        let target = light.count / 2 // needs more than Light, still reachable with text kept
        let r = try PDFTools.compress(src, fitting: target, allowPageImages: false)
        #expect(r.fits)
        #expect(r.data.count <= target)
        #expect(r.settings?.method == .images)
        #expect(Fixture.markers(r.data) == [1, 2])
    }

    @Test func picksHighestQualityThatFits() throws {
        let src = Fixture.pdf(pages: 1, image: true)
        let target = try PDFTools.compress(src, settings: PDFTools.imageLadder[3]).count
        let r = try PDFTools.compress(src, fitting: target, allowPageImages: false)
        let chosen = try #require(r.settings)
        // No better (earlier) step fits; the chosen step does.
        let index = try #require(PDFTools.imageLadder.firstIndex(of: chosen))
        #expect(index <= 3)
        if index > 0 {
            #expect(try PDFTools.compress(src, settings: PDFTools.imageLadder[index - 1]).count > target)
        }
    }

    @Test func impossibleTargetReportsSmallest() throws {
        let src = Fixture.pdf(pages: 2, image: true)
        let r = try PDFTools.compress(src, fitting: 2_000, allowPageImages: false)
        #expect(!r.fits)
        #expect(r.data.count < src.count)
        #expect(r.data.count > 2_000)
    }

    @Test func pageImagesWhenAllowed() throws {
        let src = Fixture.pdf(pages: 2, vectors: 4000) // vector-heavy: re-encoding images can't help
        let smallestWithText = try PDFTools.compress(src, settings: PDFTools.imageLadder.last!).count
        let r = try PDFTools.compress(src, fitting: smallestWithText - 1, allowPageImages: true, grayscale: true)
        #expect(r.fits)
        #expect(r.settings?.method == .pageImages)
        #expect(r.settings?.grayscale == true)
        #expect(PDFTools.pageCount(r.data) == 2)
    }

    @Test func pageImagesKeepPageSizesAndUprightOrientation() throws {
        let src = Fixture.rotating(Fixture.pdf(pages: 2, size: CGSize(width: 400, height: 600), image: true),
                                 page: 1, by: 90)
        let out = try PDFTools.compress(src, settings: CompressSettings(method: .pageImages, dpi: 72, quality: 0.5))
        let doc = try #require(PDFDocument(data: out))
        #expect(doc.page(at: 0)?.bounds(for: .mediaBox).size == CGSize(width: 400, height: 600))
        // The rotated page becomes an upright landscape page with no rotation flag.
        #expect(doc.page(at: 1)?.bounds(for: .mediaBox).size == CGSize(width: 600, height: 400))
        #expect(doc.page(at: 1)?.rotation == 0)
        #expect(Fixture.markers(out) == [nil, nil]) // pages are pictures now: no text layer
    }

    @Test func grayscalePagesHaveNoColor() throws {
        let src = Fixture.pdf(pages: 1, image: true)
        let out = try PDFTools.compress(src, settings: CompressSettings(method: .pageImages, dpi: 72, quality: 0.8,
                                                                        grayscale: true))
        let doc = try #require(PDFDocument(data: out))
        let page = try #require(doc.documentRef?.page(at: 1))
        let img = try #require(PageJob(page: page, rotation: 0, size: .original, orientation: .auto, margin: .none)
            .thumbnail(scale: 0.5))
        let ctx = CGContext(data: nil, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: img.width * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        let px = ctx.data!.assumingMemoryBound(to: UInt8.self)
        var maxSpread = 0
        for i in stride(from: 0, to: img.width * img.height * 4, by: 4) {
            let r = Int(px[i]), g = Int(px[i + 1]), b = Int(px[i + 2])
            maxSpread = max(maxSpread, max(r, g, b) - min(r, g, b))
        }
        #expect(maxSpread <= 3)
    }

    @Test func requestDispatch() throws {
        let src = Fixture.pdf(pages: 1, image: true)
        let level = try PDFTools.compress(src, .level(.recommended))
        #expect(level.settings == CompressLevel.recommended.settings)
        let custom = CompressSettings(dpi: 72, quality: 0.3)
        #expect(try PDFTools.compress(src, .custom(custom)).settings == custom)
        let text = Fixture.pdf(pages: 1)
        #expect(try PDFTools.compress(text, .custom(custom)).settings == nil) // couldn't shrink: original kept
    }
}

@Suite("Protect and unlock")
struct ProtectTests {
    @Test func protectThenUnlock() throws {
        let src = Fixture.pdf(pages: 2)
        let locked = try PDFTools.protect(src, password: "s3cret")
        #expect(PDFTools.needsPassword(locked))
        #expect(Fixture.markers(locked).isEmpty || Fixture.markers(locked) == [nil, nil]) // unreadable without pw

        #expect(throws: PDFToolError.locked) { try PDFTools.unlock(locked, password: nil) }
        #expect(throws: PDFToolError.wrongPassword) { try PDFTools.unlock(locked, password: "nope") }

        let open = try PDFTools.unlock(locked, password: "s3cret")
        #expect(!PDFTools.isProtected(open))
        #expect(Fixture.markers(open) == [1, 2])
    }

    @Test func restrictionsWithoutLiftingByOpenPassword() throws {
        let locked = try PDFTools.protect(Fixture.pdf(pages: 1), password: "pw", allowPrinting: true, allowCopying: false)
        let doc = try #require(PDFDocument(data: locked))
        #expect(doc.unlock(withPassword: "pw"))
        #expect(doc.allowsPrinting)
        #expect(!doc.allowsCopying) // the open password doesn't grant owner rights
    }

    @Test func unlockRemovesRestrictionsOnlyEncryption() throws {
        // Restricted but openable (owner password only): unlocks without a password.
        let restricted = try PDFTools.protect(Fixture.pdf(pages: 1), password: "pw", allowCopying: false)
        let opened = try PDFTools.unlock(restricted, password: "pw")
        let doc = try #require(PDFDocument(data: opened))
        #expect(!doc.isEncrypted)
        #expect(doc.allowsCopying)
    }

    @Test func unlockRejectsUnprotected() {
        #expect(throws: PDFToolError.notProtected) { try PDFTools.unlock(Fixture.pdf(pages: 1), password: nil) }
    }

    @Test func protectNeedsPassword() {
        #expect(throws: PDFToolError.emptyPassword) { try PDFTools.protect(Fixture.pdf(pages: 1), password: "") }
    }
}

@Suite("Page numbers")
struct PageNumberTests {
    @Test func numbersEveryPage() throws {
        var style = PageNumberStyle()
        style.format = .pageOf
        let out = try PDFTools.addPageNumbers(Fixture.pdf(pages: 3), style: style)
        for i in 0..<3 { #expect(Fixture.text(out, page: i).contains("Page \(i + 1) of 3")) }
        #expect(Fixture.markers(out) == [1, 2, 3]) // original content kept
    }

    @Test func skippedPagesAndStartNumber() throws {
        var style = PageNumberStyle()
        style.format = .slash
        style.startAt = 5
        let out = try PDFTools.addPageNumbers(Fixture.pdf(pages: 3), style: style, pages: [1, 2])
        #expect(!Fixture.text(out, page: 0).contains("/"))
        #expect(Fixture.text(out, page: 1).contains("5 / 6"))
        #expect(Fixture.text(out, page: 2).contains("6 / 6"))
    }

    @Test(arguments: NumberPosition.allCases)
    func positionOnUprightPage(_ position: NumberPosition) throws {
        var style = PageNumberStyle()
        style.position = position
        style.format = .pageOf
        let out = try PDFTools.addPageNumbers(Fixture.pdf(pages: 1), style: style)
        let r = try #require(Fixture.bounds(of: "Page 1 of 1", in: out, page: 0))
        let (ax, top) = position.anchor
        #expect(top ? r.minY > 792 - 60 : r.maxY < 60)
        switch ax {
        case 0: #expect(abs(r.minX - style.margin) < 4)
        case 1: #expect(abs(r.maxX - (612 - style.margin)) < 4)
        default: #expect(abs(r.midX - 306) < 4)
        }
    }

    @Test func rotatedPageGetsNumberAtVisibleBottom() throws {
        // Page shown rotated 90° clockwise: its right edge (in page space) is the bottom as seen.
        let src = Fixture.rotating(Fixture.pdf(pages: 1), page: 0, by: 90)
        var style = PageNumberStyle()
        style.format = .pageOf
        let out = try PDFTools.addPageNumbers(src, style: style)
        let r = try #require(Fixture.bounds(of: "Page 1 of 1", in: out, page: 0))
        #expect(r.minX > 612 - 60)
        #expect(abs(r.midY - 396) < 4)
    }
}

@Suite("Watermark PDF")
struct WatermarkPDFTests {
    @Test func stampsSelectedPagesOnly() throws {
        var s = WatermarkSettings()
        s.text = "DRAFT COPY"
        s.layout = .single
        let out = try PDFTools.addWatermark(Fixture.pdf(pages: 3), settings: s, pages: [0, 2])
        #expect(Fixture.text(out, page: 0).contains("DRAFT COPY"))
        #expect(!Fixture.text(out, page: 1).contains("DRAFT COPY"))
        #expect(Fixture.text(out, page: 2).contains("DRAFT COPY"))
        #expect(Fixture.markers(out) == [1, 2, 3])
    }

    @Test func emptyTextIsRejected() {
        var s = WatermarkSettings()
        s.text = "  "
        #expect(throws: PDFToolError.writeFailed) { try PDFTools.addWatermark(Fixture.pdf(pages: 1), settings: s) }
    }
}
