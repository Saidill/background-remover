import CoreGraphics
import Foundation
import Testing
@testable import BackgroundRemover

@MainActor
@Suite("PDF Tools sheet model")
struct PDFToolsModelTests {
    private func model(with data: Data) throws -> PDFToolsModel {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tools-\(UUID().uuidString).pdf")
        try data.write(to: url)
        let m = PDFToolsModel()
        m.open(url)
        return m
    }

    @Test func dragMovesTileToTarget() throws {
        let m = try model(with: Fixture.pdf(pages: 4))
        let ids = m.tiles.map(\.id)
        m.move(ids[0], onto: ids[2]) // forward: lands where page 3 was
        #expect(m.tiles.map(\.source) == [1, 2, 0, 3])
        m.move(ids[3], onto: ids[1]) // backward: lands before page 2
        #expect(m.tiles.map(\.source) == [3, 1, 2, 0])
        m.move(ids[3], onto: ids[3]) // onto itself: no change
        #expect(m.tiles.map(\.source) == [3, 1, 2, 0])
    }

    @Test func rotateAndDeleteSelection() throws {
        let m = try model(with: Fixture.pdf(pages: 3))
        #expect(!m.canRun(.organize)) // nothing changed yet
        m.rotate(by: 90) // nothing selected: every page
        #expect(m.tiles.map(\.rotation) == [90, 90, 90])
        m.toggleSelect(m.tiles[1])
        m.rotate(by: 270)
        #expect(m.tiles.map(\.rotation) == [90, 0, 90])
        m.deleteSelected()
        #expect(m.tiles.map(\.source) == [0, 2])
        #expect(m.selection.isEmpty)
        #expect(m.canRun(.organize))
        m.resetOrganize()
        #expect(!m.organizeChanged)
    }

    @Test func lockedFileOnlyAllowsUnlock() throws {
        let locked = try PDFTools.protect(Fixture.pdf(pages: 2), password: "pw")
        let m = try model(with: locked)
        #expect(m.locked)
        #expect(m.tool == .unlock)
        #expect(!m.canRun(.unlock)) // password not typed yet
        m.unlockPassword = "pw"
        #expect(m.canRun(.unlock))
        for tool in PDFTool.allCases where tool != .unlock { #expect(!m.canRun(tool)) }
    }

    @Test func toolValidation() throws {
        let m = try model(with: Fixture.pdf(pages: 3))
        #expect(!m.canRun(.unlock)) // not protected
        #expect(!m.canRun(.protect))
        m.password = "a"
        m.confirm = "b"
        #expect(m.passwordProblem == "The passwords don't match.")
        m.confirm = "a"
        #expect(m.canRun(.protect))

        m.targetText = "9"
        #expect(!m.canRun(.pageNumbers))
        m.targetText = "2-"
        #expect(m.targetPages == [1, 2])
        #expect(m.canRun(.pageNumbers))

        m.watermark.text = " "
        #expect(!m.canRun(.watermark))

        m.splitMode = .ranges
        m.splitText = "1, 2-3"
        #expect(m.splitGroups == [[0], [1, 2]])
    }

    @Test func compressRequestFollowsMode() throws {
        let m = try model(with: Fixture.pdf(pages: 1))
        #expect(m.compressRequest == .level(.recommended))

        m.compressMode = .target
        m.sizeLimitText = "500 KB"
        m.grayscale = true
        #expect(m.compressRequest == .target(bytes: 512_000, allowPageImages: true, grayscale: true))
        m.allowPageImages = false // grayscale only applies to page images
        #expect(m.compressRequest == .target(bytes: 512_000, allowPageImages: false, grayscale: false))
        m.sizeLimitText = "lots"
        #expect(m.compressRequest == nil)
        #expect(!m.canRun(.compress))

        m.compressMode = .custom
        m.custom = CompressSettings(method: .images, dpi: 100, quality: 0.5, grayscale: true)
        #expect(m.compressRequest == .custom(CompressSettings(method: .images, dpi: 100, quality: 0.5)))
        m.custom.method = .pageImages
        #expect(m.compressRequest == .custom(CompressSettings(method: .pageImages, dpi: 100, quality: 0.5,
                                                              grayscale: true)))
        #expect(m.canRun(.compress))
    }

    @Test func previewOverlayDrawsInPagePoints() throws {
        // A white 100×200 px thumbnail of a 50×100 pt page: a 10 pt square at the origin covers 20 px.
        let ctx = CGContext(data: nil, width: 100, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
        ctx.setFillColor(.white)
        ctx.fill(CGRect(x: 0, y: 0, width: 100, height: 200))
        let thumb = ctx.makeImage()!
        let out = try #require(PDFToolsModel.decorate(thumb, size: CGSize(width: 50, height: 100)) { c, _ in
            c.setFillColor(.black)
            c.fill(CGRect(x: 0, y: 0, width: 10, height: 10))
        })
        #expect(out.width == 100 && out.height == 200)
        let rgb = try #require(out.dataProvider?.data as Data?)
        let row = out.bytesPerRow
        func dark(_ x: Int, _ yFromBottom: Int) -> Bool { rgb[(199 - yFromBottom) * row + x * 4 + 1] < 128 }
        #expect(dark(19, 19))
        #expect(!dark(21, 21))
    }
}
