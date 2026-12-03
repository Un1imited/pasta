import XCTest
@testable import Pasta

final class HistoryDBTests: XCTestCase {
    func testBatchLoadKeepsOptionalFieldsAndEmbeddedNul() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try XCTUnwrap(HistoryDB(url: dir.appendingPathComponent("history.db")))
        var file = ClipItem(kind: .file, text: "/合成\0路径", pinned: true, sourceBundleID: "")
        file.date = Date(timeIntervalSince1970: 1.25)
        file.pinnedAt = Date(timeIntervalSince1970: 0)
        var image = ClipItem(kind: .image, imageData: Data())
        image.date = Date(timeIntervalSince1970: 2)
        image.ocrText = ""
        XCTAssertTrue(db.insert(file))
        XCTAssertTrue(db.insert(image))
        let rows = try db.loadAll()
        XCTAssertEqual(rows.map(\.id), [image.id, file.id])
        XCTAssertEqual(rows[0].storedImageByteCount, 0)
        XCTAssertNil(rows[0].text)
        XCTAssertNil(rows[0].pinnedAt)
        XCTAssertNil(rows[0].sourceBundleID)
        XCTAssertEqual(rows[0].ocrText, "")
        XCTAssertEqual(rows[1].text, "/合成\0路径")
        XCTAssertEqual(rows[1].date, file.date)
        XCTAssertTrue(rows[1].pinned)
        XCTAssertEqual(rows[1].pinnedAt, file.pinnedAt)
        XCTAssertEqual(rows[1].sourceBundleID, "")
        XCTAssertNil(rows[1].storedImageByteCount)
        XCTAssertNil(rows[1].ocrText)
    }

    func testMergeKeepsExistingRowsAndRichText() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = try XCTUnwrap(HistoryDB(url: dir.appendingPathComponent("a.db")))
        let source = dir.appendingPathComponent("b.db")
        let b = try XCTUnwrap(HistoryDB(url: source))
        let rich = Data([0, 255, 65])
        var original = ClipItem(kind: .text, text: "本地", rtfData: rich, pinned: true)
        XCTAssertTrue(a.insert(original))
        original.text = "导入冲突"
        XCTAssertTrue(b.insert(original))
        let image = ClipItem(kind: .image)
        XCTAssertTrue(b.insert(image))
        try b.checkpoint()
        XCTAssertEqual(try a.merge(from: source.path), 1)
        XCTAssertEqual(try a.merge(from: source.path), 0)
        XCTAssertEqual(a.pendingOCRIDs(), [image.id])
        a.updateOCR(id: image.id, text: "发票")
        XCTAssertTrue(a.pendingOCRIDs().isEmpty)
        XCTAssertEqual(a.rtfData(id: original.id), rich)
        XCTAssertEqual(try a.loadAll().first { $0.id == original.id }?.text, "本地")
        a.deleteAllUnpinned()
        XCTAssertEqual(try a.loadAll().map(\.id), [original.id])
        a.delete(ids: [original.id])
        XCTAssertTrue(a.isEmpty)
    }
}
