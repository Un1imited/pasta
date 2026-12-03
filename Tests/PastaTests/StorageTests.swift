import XCTest
@testable import Pasta

final class StorageTests: XCTestCase {
    func testImageSizesFilterCandidatesButBytesDecideEquality() {
        var a = ClipItem(kind: .image, imageData: Data([1, 2, 3]))
        XCTAssertTrue(a.sameContent(as: ClipItem(kind: .image, imageData: Data([1, 2, 3]))))
        XCTAssertFalse(a.sameContent(as: ClipItem(kind: .image, imageData: Data([1, 2, 4]))))
        a.storedImageByteCount = 3
        a.imageData = nil
        XCTAssertEqual(a.imageByteCount, 3)
    }
    func testDragFilesSeparateSameSecondAndExpireIndependently() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let drag = DragImageFiles(root: root)
        var a = ClipItem(kind: .image, imageData: Data([1, 2]))
        var b = ClipItem(kind: .image, imageData: Data([3, 4]))
        b.date = a.date
        let first = try drag.file(for: a)
        let second = try drag.file(for: b)
        XCTAssertEqual(first.lastPathComponent, second.lastPathComponent)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try Data(contentsOf: first), Data([1, 2]))
        XCTAssertEqual(try Data(contentsOf: second), Data([3, 4]))
        a.date.addTimeInterval(60)
        XCTAssertEqual(try drag.file(for: a), first)
        let expired = first.deletingLastPathComponent()
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: expired.path)
        drag.cleanup()
        XCTAssertEqual(try drag.file(for: b), second) // Ordered after cleanup on the same queue.
        XCTAssertFalse(fm.fileExists(atPath: expired.path))
    }
}
