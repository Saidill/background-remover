import Testing
@testable import BackgroundRemover

@Suite("Page ranges")
struct PageRangeTests {
    @Test func emptyMeansAll() {
        #expect(parsePageRange("", pageCount: 3) == [0, 1, 2])
        #expect(parsePageRange("all", pageCount: 2) == [0, 1])
    }

    @Test func listsAndRanges() {
        #expect(parsePageRange("1-3, 5", pageCount: 6) == [0, 1, 2, 4])
        #expect(parsePageRange("4-", pageCount: 6) == [3, 4, 5])
        #expect(parsePageRange("-2", pageCount: 6) == [0, 1])
        #expect(parsePageRange("2, 2, 1", pageCount: 3) == [1, 0]) // duplicates dropped, order kept
    }

    @Test func rejectsInvalid() {
        #expect(parsePageRange("0", pageCount: 3) == nil)
        #expect(parsePageRange("4", pageCount: 3) == nil)
        #expect(parsePageRange("3-1", pageCount: 3) == nil)
        #expect(parsePageRange("a", pageCount: 3) == nil)
        #expect(parsePageRange("1-2-3", pageCount: 3) == nil)
    }
}
