import Foundation
import RustSearch

/// The store serializes access on dbQueue. Rust owns the connection and transactions.
final class HistoryDB {
    private let handle: OpaquePointer

    init?(url: URL) {
        guard let db = pasta_db_open(url.path) else { return nil }
        handle = db
    }

    deinit { pasta_db_close(handle) }

    private func request(_ op: String, _ args: [String: Any] = [:], blob: Data? = nil) -> Data? {
        var fields = args
        fields["op"] = op
        guard let encoded = try? JSONSerialization.data(withJSONObject: fields) else { return nil }
        return encoded.withUnsafeBytes { input in
            func execute(_ raw: UnsafeRawBufferPointer?) -> Data? {
                var count = 0
                guard let bytes = pasta_db_request(handle, input.bindMemory(to: UInt8.self).baseAddress, input.count,
                                                   raw?.bindMemory(to: UInt8.self).baseAddress, raw?.count ?? 0, &count)
                else { return nil }
                defer { pasta_db_release(bytes, count) }
                return Data(bytes: bytes, count: count)
            }
            if let blob { return blob.withUnsafeBytes { execute($0) } }
            return execute(nil)
        }
    }

    private func metadata(_ item: ClipItem) -> [String: Any] {
        var row: [String: Any] = ["id": item.id.uuidString, "kind": item.kind.rawValue,
                                  "pinned": item.pinned, "date": item.date.timeIntervalSince1970]
        row["image_byte_count"] = item.imageByteCount
        row["text"] = item.text
        row["ocr_text"] = item.ocrText
        row["source_bundle_id"] = item.sourceBundleID
        row["pinned_at"] = item.pinnedAt?.timeIntervalSince1970
        return row
    }
    @discardableResult
    func insert(_ item: ClipItem) -> Bool {
        request("insert", ["item": metadata(item)], blob: item.rtfData) != nil
    }
    func legacyCommitted() throws -> Bool {
        guard let value = request("legacy_committed") else { throw CocoaError(.fileReadUnknown) }
        return try JSONDecoder().decode(Bool.self, from: value)
    }
    func migrateLegacy(_ items: [ClipItem]) throws {
        var rich = Data()
        let rows = items.map { item -> [String: Any] in
            var row: [String: Any] = ["item": metadata(item)]
            if let data = item.rtfData {
                row["rtf_length"] = data.count
                rich.append(data)
            }
            return row
        }
        guard request("migrate_legacy", ["rows": rows], blob: rich) != nil else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func updateOCR(id: UUID, text: String) { _ = request("ocr", ["id": id.uuidString, "text": text]) }
    func updatePinned(id: UUID, pinned: Bool, pinnedAt: Date?) {
        var args: [String: Any] = ["id": id.uuidString, "pinned": pinned]
        args["date"] = pinnedAt?.timeIntervalSince1970
        _ = request("pin", args)
    }
    func touch(id: UUID, date: Date) { _ = request("touch", ["id": id.uuidString, "date": date.timeIntervalSince1970]) }
    @discardableResult
    func delete(ids: [UUID]) -> Bool { request("delete", ["ids": ids.map(\.uuidString)]) != nil }
    func deleteAllUnpinned() { _ = request("clear") }

    func pendingOCRIDs() -> [UUID] {
        guard let bytes = request("pending"), let ids = try? JSONDecoder().decode([String].self, from: bytes) else { return [] }
        return ids.compactMap(UUID.init(uuidString:))
    }

    func loadAll() throws -> [ClipItem] {
        var items: [ClipItem] = []
        let ok = withUnsafeMutablePointer(to: &items) { result in
            pasta_db_load(handle, result) { context, base, count in
                let result = context!.assumingMemoryBound(to: [ClipItem].self)
                result.pointee.reserveCapacity(count)
                for row in UnsafeBufferPointer(start: base, count: count) {
                    guard let rawID = row.id.string, let id = UUID(uuidString: rawID),
                          let rawKind = row.kind.string, let kind = ClipItem.Kind(rawValue: rawKind)
                    else { continue }
                    var item = ClipItem(id: id, kind: kind, text: row.text.string, pinned: row.pinned,
                                        date: Date(timeIntervalSince1970: row.date), sourceBundleID: row.source_bundle_id.string)
                    if row.has_pinned_at { item.pinnedAt = Date(timeIntervalSince1970: row.pinned_at) }
                    if row.has_image_byte_count { item.storedImageByteCount = Int(row.image_byte_count) }
                    item.ocrText = row.ocr_text.string
                    if let full = row.pinyin_full.string, let initials = row.pinyin_initials.string {
                        item.cachedPinyin = [full, initials]
                    }
                    result.pointee.append(item)
                }
            }
        }
        guard ok else { throw CocoaError(.fileReadCorruptFile) }
        return items
    }

    func rtfData(id: UUID) -> Data? {
        guard let data = request("rtf", ["id": id.uuidString]), !data.isEmpty else { return nil }
        return data
    }
    var isEmpty: Bool { request("empty") == Data("true".utf8) }

    func exportBackup(to url: URL) throws {
        guard request("export", ["path": url.path]) != nil else {
            throw NSError(domain: "Pasta", code: 1, userInfo: [NSLocalizedDescriptionKey: "压缩备份失败"])
        }
    }
    func importBackup(from url: URL) throws -> Int {
        guard let data = request("import", ["path": url.path]) else {
            throw NSError(domain: "Pasta", code: 2, userInfo: [NSLocalizedDescriptionKey: "导入失败：无法读取 Pasta 备份"])
        }
        return try JSONDecoder().decode(Int.self, from: data)
    }
    func checkpoint() throws {
        guard request("checkpoint") != nil else { throw CocoaError(.fileWriteUnknown) }
    }
    func merge(from path: String) throws -> Int {
        guard let data = request("merge", ["path":path]) else { throw CocoaError(.fileReadCorruptFile) }
        return try JSONDecoder().decode(Int.self, from: data)
    }
}

private extension PastaString {
    var string: String? {
        guard let data else { return nil }
        return String(decoding: UnsafeBufferPointer(start: data, count: length), as: UTF8.self)
    }
}
