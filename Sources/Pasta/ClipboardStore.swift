import AppKit

/// 历史记录的内存模型 + 本地持久化。
///
/// 持久化 v3（EcoPaste 同构）：SQLite 存元数据 + rtf（history.db，WAL），
/// 图片二进制外置 images/<id>.png。内存里只保留展示/搜索所需的元数据，
/// rtf / 图片入库后即从内存释放，粘贴时按需回读。
/// v2（history.json + 图片外置）与 v1（裸数组、图片内联）在首启时自动迁移，
/// 原 JSON 保留为 history.json.v2.bak。
final class ClipboardStore {
    private(set) var items: [ClipItem] = []
    var onChange: ((HistorySearchChange) -> Void)?
    private var needsPersistenceWarning = false
    var onPersistenceFailure: (() -> Void)? {
        didSet {
            if needsPersistenceWarning, let onPersistenceFailure {
                needsPersistenceWarning = false
                onPersistenceFailure()
            }
        }
    }
    private func warnPersistenceFailure() {
        if let onPersistenceFailure { onPersistenceFailure() }
        else { needsPersistenceWarning = true }
    }
    private(set) var migrationFailed = false
    /// 超大图片被丢弃时回调（主线程，参数为字节数）。
    var onImageTooLarge: ((Int) -> Void)?
    /// 数据库打不开：本次会话仅内存运行（面板首次唤起时提示用户）。
    private(set) var dbUnavailable = false
    /// 正在排队/识别中的图片 OCR（主线程读写）：搜索无结果时归因「还在识别中」用。
    private(set) var pendingOCR = Set<UUID>()

    private let maxImageBytes = 8 * 1024 * 1024
    /// 图片入库上限（MB），提示文案用。
    var maxImageMB: Int { maxImageBytes / (1024 * 1024) }
    private let dbURL: URL
    private let jsonURL: URL            // 仅迁移用
    private var db: HistoryDB?
    // Accessed on dbQueue. A failed local write takes precedence over an imported copy.
    private var unsavedIDs = Set<UUID>()
    // Main-thread tokens distinguish successive saves of the same UUID after undo.
    private var pendingWrites: [UUID: UUID] = [:]
    /// 所有 DB 写操作的串行队列；读在启动时同步做一次
    private let dbQueue = DispatchQueue(label: "com.local.pasta.db", qos: .utility)

    /// 迁移解码用（v2 信封格式）
    private struct HistoryFile: Codable {
        var version: Int
        var items: [ClipItem]
    }

    init() {
        let support = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Pasta", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        dbURL = support.appendingPathComponent("history.db")
        jsonURL = support.appendingPathComponent("history.json")
        _ = ClipItem.imagesDir                       // 确保图片目录存在
        Self.excludeFromBackup(support)              // 剪贴历史不进 Time Machine：备份会让敏感内容永久化

        db = HistoryDB(url: dbURL)
        if db == nil {
            dbUnavailable = true
            NSLog("Pasta: 数据库不可用，本次会话仅内存运行")
        }
        if let db {
            do { try migrateFromJSONIfNeeded(db) }
            catch {
                migrationFailed = true
                NSLog("Pasta: 旧历史迁移未完成，保留原文件等待重试：%@", error.localizedDescription)
            }
        }
        if let db {
            do {
                items = try db.loadAll()
                // A recovered database can still reference these images in its archived copy.
                let files = try FileManager.default.contentsOfDirectory(atPath: support.path)
                if !migrationFailed { purgeExpiredInternal() }
                if !migrationFailed && !files.contains(where: { $0.hasPrefix("history.db.corrupt-") || $0.hasPrefix("history.json.corrupt-") }) {
                    sweepOrphanImages()
                }
            } catch {
                dbUnavailable = true
                self.db = nil
                NSLog("Pasta: 加载历史失败，保留数据库和图片")
            }
        }

        // 在后台预热首屏缩略图。
        let snapshot = items
        DispatchQueue.global(qos: .utility).async {
            snapshot.prefix(300).filter { $0.kind == .image }.prefix(40).forEach { _ = $0.thumbnail }
        }

        // 历史图片的 OCR 回填：逐张排进 OCR 串行低优先级队列（文件读取也在该队列上）
        for item in snapshot where item.kind == .image && (item.ocrText ?? "").isEmpty {
            scheduleOCR(for: item)
        }
    }

    // MARK: - OCR（图片文字进搜索索引）

    /// 图片入库/回填时排一次本地文字识别；识别到内容才更新（无文字的图不反复重试本次会话内已处理）。
    /// 排队与完成都记入 pendingOCR：搜索无结果时面板据此归因「截图还在识别中」。
    private func scheduleOCR(for item: ClipItem) {
        guard item.kind == .image else { return }
        let id = item.id
        let mem = item.imageData
        let file = item.imageFileURL
        pendingOCR.insert(id)
        OCRService.recognize(provider: { mem ?? (try? Data(contentsOf: file)) }) { [weak self] text in
            DispatchQueue.main.async { self?.finishOCR(id: id, text: text) }
        }
    }

    /// OCR 完成（含识别为空）：清 pending；有文字才更新索引并通知刷新（卡片 OCR 微标）。
    private func finishOCR(id: UUID, text: String?) {
        pendingOCR.remove(id)
        guard let text else { return }
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].ocrText = text
        dbQueue.async { [weak self] in self?.db?.updateOCR(id: id, text: text) }
        onChange?(.ocrChanged(id: id, position: idx))
    }

    /// 单实例守护：对锁文件加排他 flock。返回 false 表示已有另一个 Pasta
    /// （App 或 `swift run`）在运行——双实例会竞写同一份历史库。
    static func acquireSingleInstanceLock() -> Bool {
        let dir = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Pasta", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = open(dir.appendingPathComponent(".lock").path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return true }           // 锁文件都打不开时不阻断启动
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { return true }   // fd 故意不关，持锁到进程退出
        close(fd)
        return false
    }

    /// 按时间倒序（最近在前）用于面板展示。常用项不置顶到最前，仅在「常用」标签单独汇总。
    var displayItems: [ClipItem] {
        items
    }

    func add(_ newItem: ClipItem) {
        if newItem.kind == .image, let bytes = newItem.imageData?.count, bytes > maxImageBytes {
            onImageTooLarge?(bytes)   // 不入库（避免历史膨胀），但要告诉用户，不静默消失
            return
        }
        let previousCount = items.count
        var change = HistorySearchChange.recordsChanged
        purgeExpiredInternal()
        if let idx = items.firstIndex(where: { $0.sameContent(as: newItem) }) {
            // 已存在 -> 提到最前，保留置顶状态，刷新时间。
            change = .movedToFront(idx)
            var existing = items.remove(at: idx)
            existing.date = Date()
            items.insert(existing, at: 0)
            let id = existing.id, date = existing.date
            dbQueue.async { [weak self] in self?.db?.touch(id: id, date: date) }
        } else {
            items.insert(newItem, at: 0)
            let persisted = newItem      // 值拷贝：带 rtf / 图片二进制进队列
            persist(persisted)
            scheduleOCR(for: newItem)   // 图片：本地文字识别进搜索索引
        }
        trim()
        onChange?(items.count == previousCount ? change : .recordsChanged)
    }

    /// 入库完成后释放该条目的 rtf / 图片内存（持久层已可回读）。
    private func freeHeavyBlobs(id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].rtfData = nil
        if let bytes = items[idx].imageData { items[idx].storedImageByteCount = bytes.count }
        items[idx].imageData = nil
    }

    /// 粘贴「保留格式」时按需回读 rtf（内存里不再常驻）。
    func rtfData(for id: UUID) -> Data? {
        dbQueue.sync { db?.rtfData(id: id) }
    }

    func togglePin(id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].pinned.toggle()
        let pinned = items[idx].pinned
        items[idx].pinnedAt = pinned ? Date() : nil   // 常用页按收藏时间排序，位置不随复制扰动
        let pinnedAt = items[idx].pinnedAt
        dbQueue.async { [weak self] in self?.db?.updatePinned(id: id, pinned: pinned, pinnedAt: pinnedAt) }
        onChange?(.favoritesChanged)
    }

    /// 最近一次删除的缓冲，供 ⌘Z 撤销。图片文件在缓冲期间保留，
    /// 直到被下一次删除顶替（或进程退出后由下次启动的孤儿清扫回收）。
    private var lastDeleted: (item: ClipItem, index: Int)?

    private func commitDeletion(_ ids: [UUID]) -> Bool {
        guard !ids.isEmpty else { return true }
        let committed = dbQueue.sync {
            guard let db else { return true }  // Memory-only session.
            guard db.delete(ids: ids) else { return false }
            unsavedIDs.subtract(ids)
            return true
        }
        if committed {
            for id in ids { pendingWrites.removeValue(forKey: id) }
        } else { warnPersistenceFailure() }
        return committed
    }

    private func discardUndo() {
        guard let old = lastDeleted else { return }
        lastDeleted = nil
        if !items.contains(where: { $0.id == old.item.id }) { removeArtifacts(of: old.item) }
    }

    @discardableResult
    func delete(id: UUID) -> Bool {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return false }
        var buffered = items[idx]
        buffered.rtfData = buffered.rtfData ?? rtfData(for: id)
        guard commitDeletion([id]) else { return false }
        discardUndo()
        lastDeleted = (buffered, idx)
        items.remove(at: idx)
        onChange?(.recordsChanged)
        return true
    }

    /// 撤销最近一次删除，恢复到原位置。返回恢复的条目（无可撤销时为 nil）。
    @discardableResult
    func undeleteLast() -> ClipItem? {
        guard let (item, idx) = lastDeleted else { return nil }
        lastDeleted = nil
        if let live = items.first(where: { $0.id == item.id }) { return live }
        items.insert(item, at: min(idx, items.count))
        persist(item)
        onChange?(.recordsChanged)
        return item
    }

    func clear() {
        let removed = items.filter { !$0.pinned }
        guard commitDeletion(removed.map(\.id)) else { return }
        items.removeAll { !$0.pinned }
        removed.forEach(removeArtifacts)
        discardUndo()
        onChange?(.recordsChanged)
    }

    /// 按过期设置清理非置顶的旧记录（外部/定时调用，会通知刷新）。
    func purgeExpired() {
        if purgeExpiredInternal() {
            onChange?(.recordsChanged)
        }
    }

    @discardableResult
    private func purgeExpiredInternal() -> Bool {
        let days = Settings.shared.expirationDays
        guard days > 0 else { return false }
        let cutoff = Date().addingTimeInterval(-Double(days) * 86400)
        let expired = items.filter { !$0.pinned && $0.date < cutoff }
        guard !expired.isEmpty, commitDeletion(expired.map(\.id)) else { return false }
        items.removeAll { !$0.pinned && $0.date < cutoff }
        expired.forEach(removeArtifacts)
        return true
    }

    /// 容量设置变更后按新上限收缩（AppDelegate 监听设置变化调用）。
    func applyHistoryLimit() {
        let before = items.count
        trim()
        if items.count != before { onChange?(.recordsChanged) }
    }

    private func trim() {
        let limit = Settings.shared.maxHistoryItems   // 非收藏上限（偏好可调 500–5000）
        var kept = 0
        var dropped: [ClipItem] = []
        let retained = items.filter { item in
            if item.pinned { return true }
            if kept < limit { kept += 1; return true }
            dropped.append(item)
            return false
        }
        guard !dropped.isEmpty, commitDeletion(dropped.map(\.id)) else { return }
        items = retained
        dropped.forEach(removeArtifacts)
    }

    /// 退出前排空在途的数据库写（每笔写本就即时提交，这里只等队列清空）。
    func flush() {
        dbQueue.sync {}
    }

    // MARK: - 备份导出 / 导入

    /// 导出备份 zip：history.db（checkpoint 后的完整单文件）+ images/ 目录。
    func exportBackup(to dest: URL) throws {
        try dbQueue.sync {
            guard let db else { throw CocoaError(.fileReadUnknown) }
            try db.exportBackup(to: dest)
        }
    }

    func importBackup(from zip: URL) throws -> Int {
        let (added, stored, failed) = try dbQueue.sync {
            guard let db else { throw CocoaError(.fileWriteUnknown) }
            let added = try db.importBackup(from: zip)
            return (added, try db.loadAll(), unsavedIDs)
        }

        var ids = Set<UUID>()
        var merged = stored.filter { !failed.contains($0.id) && ids.insert($0.id).inserted }
        let localOnly = items.filter { ids.insert($0.id).inserted }
        if !localOnly.isEmpty {
            merged.append(contentsOf: localOnly)
            merged.sort { $0.date > $1.date }
        }
        items = merged
        if let old = lastDeleted, ids.contains(old.item.id) {
            lastDeleted = nil  // The restored record now owns its image.
        }
        trim()
        onChange?(.recordsChanged)
        // 旧备份合并进来的图片可能没有 OCR：补排识别
        let pending = Set(dbQueue.sync { db?.pendingOCRIDs() ?? [] })
        for item in items where pending.contains(item.id) { scheduleOCR(for: item) }
        return added
    }

    /// 自动备份的当前记录数（AppDelegate 提示用）。
    var count: Int { items.count }

    // MARK: - 图片文件

    private func persist(_ item: ClipItem) {
        guard db != nil else { return }
        let token = UUID()
        pendingWrites[item.id] = token
        dbQueue.async { [weak self] in
            guard let self, let db = self.db else { return }
            do {
                try self.persistImage(of: item)
                guard db.insert(item) else { throw CocoaError(.fileWriteUnknown) }
                self.unsavedIDs.remove(item.id)
                DispatchQueue.main.async {
                    guard self.pendingWrites[item.id] == token else { return }
                    self.pendingWrites.removeValue(forKey: item.id)
                    self.freeHeavyBlobs(id: item.id)
                }
            } catch {
                self.unsavedIDs.insert(item.id)
                NSLog("Pasta: 历史保存失败，保留内存内容：%@", error.localizedDescription)
                DispatchQueue.main.async {
                    guard self.pendingWrites[item.id] == token else { return }
                    self.pendingWrites.removeValue(forKey: item.id)
                    self.warnPersistenceFailure()
                }
            }
        }
    }

    private func persistImage(of item: ClipItem) throws {
        guard item.kind == .image else { return }
        if let data = item.imageData {
            try data.write(to: item.imageFileURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: item.imageFileURL.path)
        } else {
            let file = try FileHandle(forReadingFrom: item.imageFileURL)
            defer { try? file.close() }
            guard try file.read(upToCount: 1)?.isEmpty == false else { throw CocoaError(.fileReadCorruptFile) }
        }
    }

    private func removeArtifacts(of item: ClipItem) {
        if db != nil && item.kind == .image {
            try? FileManager.default.removeItem(at: item.imageFileURL)
        }
        ClipItem.purgeCaches(id: item.id)
    }

    /// 启动时回收无主图片文件（如撤销缓冲未消费就退出留下的）。
    private func sweepOrphanImages() {
        let ids = Set(items.map { $0.id.uuidString })
        let files = (try? FileManager.default.contentsOfDirectory(
            at: ClipItem.imagesDir, includingPropertiesForKeys: nil)) ?? []
        for f in files where f.pathExtension == "png"
            && !ids.contains(f.deletingPathExtension().lastPathComponent) {
            try? FileManager.default.removeItem(at: f)
        }
    }

    // MARK: - v1/v2 → v3 迁移

    private func migrateFromJSONIfNeeded(_ db: HistoryDB) throws {
        guard FileManager.default.fileExists(atPath: jsonURL.path) else { return }
        var backup = jsonURL.appendingPathExtension("v2.bak")
        if FileManager.default.fileExists(atPath: backup.path) {
            backup = backup.appendingPathExtension(UUID().uuidString)
        }
        if try db.legacyCommitted() {
            try FileManager.default.moveItem(at: jsonURL, to: backup)
            return
        }
        let data = try Data(contentsOf: jsonURL)
        let dec = JSONDecoder()
        let migrated: [ClipItem]
        if let file = try? dec.decode(HistoryFile.self, from: data) {
            migrated = file.items
        } else if let legacy = try? dec.decode([ClipItem].self, from: data) {
            migrated = legacy
        } else {
            // 损坏：保留现场，从空库启动；不动图片目录（现场 json 可能还引用它们）
            let ts = Int(Date().timeIntervalSince1970)
            try FileManager.default.moveItem(at: jsonURL, to: jsonURL.appendingPathExtension("corrupt-\(ts)"))
            NSLog("Pasta: history.json 解码失败，已保留现场，从空库启动")
            return
        }
        // Older versions could commit a prefix of the JSON. Preserve existing rows
        // and their external image files while recovering the missing suffix.
        let storedIDs = Set(try db.loadAll().map(\.id))
        for var item in migrated where item.kind == .image {
            if storedIDs.contains(item.id) && FileManager.default.fileExists(atPath: item.imageFileURL.path) {
                item.imageData = nil
            }
            try persistImage(of: item)
        }
        try db.migrateLegacy(migrated)
        try FileManager.default.moveItem(at: jsonURL, to: backup)
        NSLog("Pasta: 历史迁移完成，原 JSON 已归档为 %@", backup.lastPathComponent)
    }

    private static func excludeFromBackup(_ url: URL) {
        var u = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? u.setResourceValues(values)
    }
}
