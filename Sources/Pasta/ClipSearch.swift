import Foundation
import RustSearch

struct SearchResults: RandomAccessCollection {
    let items: [ClipItem]
    var rows: [Int]? = nil
    var startIndex: Int { 0 }
    var endIndex: Int { rows?.count ?? items.count }
    subscript(position: Int) -> ClipItem { items[rows?[position] ?? position] }
}

enum HistorySearchChange {
    case recordsChanged
    case ocrChanged(id: UUID, position: Int)
    case movedToFront(Int)
    case favoritesChanged
}

struct SearchTransition {
    let previousRevision: UUID
    let change: HistorySearchChange
}

private struct SearchFieldBuffer {
    var bytes: [UInt8] = []
    var ends: [Int] = []
    var cached: [UInt8] = []

    mutating func append(_ text: String, pinyin: [String]?) {
        bytes.append(contentsOf: text.utf8)
        ends.append(bytes.count)
        if let pinyin, pinyin.count == 2 {
            for field in pinyin {
                bytes.append(contentsOf: field.utf8)
                ends.append(bytes.count)
            }
            cached.append(1)
        } else {
            ends.append(bytes.count)
            ends.append(bytes.count)
            cached.append(0)
        }
    }
}

final class NativeSearchIndex {
    private let handle: OpaquePointer
    private var slots: [UUID: Int] = [:]
    private var texts: [String] = []
    private var vacant: [Int] = []
    private(set) var historyOrder: [Int]? // nil when native and display order coincide

    init(_ items: [ClipItem], backgroundSort: Bool = false) {
        var fields = SearchFieldBuffer()
        for (row, item) in items.enumerated() {
            let text = item.searchText
            slots[item.id] = row
            texts.append(text)
            fields.append(text, pinyin: item.cachedPinyin)
        }
        handle = pasta_search_build(fields.bytes, fields.ends, fields.cached, items.count, backgroundSort)!
    }

    deinit { pasta_search_free(handle) }

    func synchronize(_ items: [ClipItem]) {
        let live = Set(items.map(\.id))
        var edits: [Int: (String, [String]?)] = [:]
        for id in slots.keys.filter({ !live.contains($0) }) {
            let row = slots.removeValue(forKey: id)!
            vacant.append(row)
            texts[row] = ""
            edits[row] = ("", nil)
        }
        var order: [Int] = []
        order.reserveCapacity(items.count)
        for item in items {
            let text = item.searchText
            let row: Int
            if let existing = slots[item.id] {
                row = existing
                if texts[row] != text { edits[row] = (text, item.cachedPinyin) }
            } else {
                row = vacant.popLast() ?? texts.count
                if row == texts.count { texts.append("") }
                slots[item.id] = row
                edits[row] = (text, item.cachedPinyin)
            }
            texts[row] = text
            order.append(row)
        }
        historyOrder = items.count == texts.count && order.indices.allSatisfy { order[$0] == $0 } ? nil : order
        guard !edits.isEmpty else { return }
        var rows: [Int] = []
        var fields = SearchFieldBuffer()
        for (row, field) in edits {
            rows.append(row)
            fields.append(field.0, pinyin: field.1)
        }
        let updated = pasta_search_replace(handle, rows, fields.bytes, fields.ends, fields.cached, rows.count)
        precondition(updated)
    }

    func updateOCR(_ items: [ClipItem], id: UUID, position: Int) {
        guard items.indices.contains(position), items[position].id == id, let slot = slots[id] else {
            synchronize(items)
            return
        }
        let item = items[position]
        let text = item.searchText
        guard text != texts[slot] else { return }
        var fields = SearchFieldBuffer()
        fields.append(text, pinyin: item.cachedPinyin)
        precondition(pasta_search_replace(handle, [slot], fields.bytes, fields.ends, fields.cached, 1))
        texts[slot] = text
    }

    func moveToFront(_ position: Int) {
        guard position != 0 else { return }
        if historyOrder == nil { historyOrder = Array(texts.indices) }
        let slot = historyOrder!.remove(at: position)
        historyOrder!.insert(slot, at: 0)
    }

    func order(for items: [ClipItem]) -> [Int] { items.map { slots[$0.id]! } }

    func match(_ items: [ClipItem], query: String, order: [Int]? = nil) -> SearchResults {
        let bytes = Array(query.utf8)
        if let order {
            return withUnsafeTemporaryAllocation(of: UInt64.self, capacity: (texts.count + 63) / 64) { hits in
                let n = pasta_search_bits(handle, bytes, bytes.count, hits.baseAddress, hits.count)
                if n == 0 { return SearchResults(items: items, rows: []) }
                if n == texts.count { return SearchResults(items: items) }
                var matches: [Int] = []
                matches.reserveCapacity(min(n, order.count))
                for (position, slot) in order.enumerated() where hits[slot >> 6] & (1 << (slot & 63)) != 0 {
                    matches.append(position)
                }
                return SearchResults(items: items, rows: matches)
            }
        }
        return withUnsafeTemporaryAllocation(of: Int.self, capacity: texts.count) { rows in
            let n = pasta_search_rows(handle, bytes, bytes.count, rows.baseAddress)
            return SearchResults(items: items, rows: Array(rows.prefix(n)))
        }
    }
}

/// 搜索只处理值快照，后台过滤；新的查询、清空、隐藏都会取消旧批次。
/// completion 始终在主线程，且只允许当前查询回填 UI。
final class ClipSearch {
    private let queue = DispatchQueue(label: "com.local.pasta.search", qos: .userInitiated)
    private let lock = NSLock()
    private var generation = 0

    @discardableResult
    func cancel() -> Int {
        lock.lock()
        defer { lock.unlock() }
        generation += 1
        return generation
    }

    private func isCurrent(_ token: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return token == generation
    }

    // Accessed exclusively on the serial search queue.
    private var cached: (revision: UUID, index: NativeSearchIndex)?
    private var pinnedOrder: [Int]?
    func prepare(_ items: [ClipItem], revision: UUID) {
        queue.async { [self] in
            cached = (revision, NativeSearchIndex(items, backgroundSort: true))
            pinnedOrder = nil
        }
    }

    func search(_ items: [ClipItem], query: String, revision: UUID = UUID(), pinned: Bool = false, history: [ClipItem]? = nil, transition: SearchTransition? = nil, completion: @escaping (SearchResults) -> Void) {
        let token = cancel()
        queue.async { [self] in
            guard isCurrent(token) else { return }
            if cached?.revision != revision {
                let all = history ?? items
                if let index = cached?.index {
                    // A skipped generation can include several edits: reconcile the full snapshot then.
                    if let transition, cached?.revision == transition.previousRevision {
                        switch transition.change {
                        case .movedToFront(let position): index.moveToFront(position)
                        case .ocrChanged(let id, let position): index.updateOCR(all, id: id, position: position)
                        case .favoritesChanged: break
                        case .recordsChanged: index.synchronize(all)
                        }
                    } else {
                        index.synchronize(all)
                    }
                    cached = (revision, index)
                } else {
                    cached = (revision, NativeSearchIndex(all))
                }
                pinnedOrder = nil
            }
            guard isCurrent(token), let index = cached?.index else { return }
            if pinned && pinnedOrder == nil { pinnedOrder = index.order(for: items) }
            let result = index.match(items, query: query, order: pinned ? pinnedOrder : index.historyOrder)
            DispatchQueue.main.async { [self] in
                guard isCurrent(token) else { return }
                completion(result)
            }
        }
    }
}
