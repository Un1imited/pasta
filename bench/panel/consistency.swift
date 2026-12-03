import AppKit

private struct CheckFailure: Error { let message: String }
private func check(_ value: Bool, _ message: String) throws {
    if !value { throw CheckFailure(message: message) }
}

func verifyConsistency(_ mode: String, store: ClipboardStore, home: URL, support: URL) throws {
    let url = support.appendingPathComponent("Pasta/history.db")
    let db = HistoryDB(url: url)!
    func executeSQL(_ sql: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [url.path, sql]
        try process.run()
        process.waitUntilExit()
        try check(process.terminationStatus == 0, "fixture SQL failed")
    }
    let bytes = Data([1,2,3])
    var image = ClipItem(kind: .image, imageData: bytes)
    var other = ClipItem(kind: .text, text: "other", pinned: true)
    other.date = image.date.addingTimeInterval(-1)
    store.add(other)
    if mode == "expiry" { image.date = Date().addingTimeInterval(-86400 * 181) }
    store.add(image)
    store.flush()
    let archive = home.appendingPathComponent("fixture.zip")
    try store.exportBackup(to: archive)

    switch mode {
    case "restore-delete", "restore-undo":
        store.delete(id: image.id)
        store.flush()
        let added = try store.importBackup(from: archive)
        try check(added == 1, "backup did not restore the deleted image")
        if mode == "restore-delete" { store.delete(id: other.id) }
        else { _ = store.undeleteLast() }
        store.flush()
        let rows = try db.loadAll()
        try check(store.items.filter { $0.id == image.id }.count == 1, "duplicate in-memory UUID")
        try check(rows.filter { $0.id == image.id }.count == 1, "missing restored database row")
        try check((try? Data(contentsOf: image.imageFileURL)) == bytes, "restored image file removed")

    case "unsaved-import":
        let unsaved = ClipItem(kind: .image, imageData: Data([4,5,6]))
        // Prevent the image writer from creating the PNG.
        try FileManager.default.createDirectory(at: unsaved.imageFileURL, withIntermediateDirectories: false)
        store.add(unsaved)
        let rich = Data([0,42,255])
        let text = ClipItem(kind: .text, text: "rich", rtfData: rich)
        try executeSQL("CREATE TRIGGER fail_insert BEFORE INSERT ON items WHEN new.text='rich' BEGIN SELECT RAISE(ABORT,'fixture'); END")
        store.add(text)
        store.flush()
        try executeSQL("DROP TRIGGER fail_insert")
        let savedIDs = Set(try db.loadAll().map(\.id))
        try check(savedIDs == [image.id, other.id], "fixture unexpectedly saved a memory-only record")
        for _ in 0..<2 {
            let added = try store.importBackup(from: archive)
            try check(added == 0, "unchanged backup counted existing rows")
            try check(store.items.map(\.id) == [text.id, unsaved.id, image.id, other.id], "lost records, duplicate IDs or incorrect display order")
            try check(store.items.first { $0.id == text.id }?.rtfData == rich, "lost rich text")
            try check(store.items.first { $0.id == unsaved.id }?.imageBytes == Data([4,5,6]), "lost image bytes")
        }

    case "failed-undo-import":
        let rich = Data([0, 42, 255])
        let text = ClipItem(kind: .text, text: "undo rich", rtfData: rich)
        store.add(text)
        store.flush()
        try store.exportBackup(to: archive)
        store.delete(id: text.id)
        try executeSQL("CREATE TRIGGER fail_undo BEFORE INSERT ON items BEGIN SELECT RAISE(ABORT,'fixture'); END")
        var warned = false
        store.onPersistenceFailure = { warned = true }
        _ = store.undeleteLast()
        store.flush()
        let deadline = Date().addingTimeInterval(3)
        while !warned && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        try check(warned && store.items.first { $0.id == text.id }?.rtfData == rich, "old write callback released unsaved undo payload")
        try executeSQL("DROP TRIGGER fail_undo")
        let added = try store.importBackup(from: archive)
        try check(added == 1 && store.items.filter { $0.id == text.id }.count == 1, "import duplicated unsaved restored UUID")
        try check(store.items.first { $0.id == text.id }?.rtfData == rich, "matching backup row replaced local rich text")

    case "clear", "expiry", "trim", "single-delete":
        if mode == "trim" {
            Settings.shared.maxHistoryItems = 500
            for i in 0..<100 { store.add(ClipItem(kind: .text, text: "newer-\(i)")) }
            store.flush()
            Settings.shared.maxHistoryItems = 100
        }
        var warnings = 0
        store.onPersistenceFailure = { warnings += 1 }
        func remove() {
            switch mode {
            case "clear": store.clear()
            case "expiry": store.purgeExpired()
            case "trim": store.applyHistoryLimit()
            default: store.delete(id: image.id)
            }
            store.flush()
        }
        let before = store.items.map(\.id)
        try executeSQL("CREATE TRIGGER fail_delete BEFORE DELETE ON items BEGIN SELECT RAISE(ABORT,'fixture'); END")
        remove()
        let persisted = try db.loadAll()
        try check(store.items.map(\.id) == before && Set(persisted.map(\.id)) == Set(before), "failed delete changed history")
        try check((try? Data(contentsOf: image.imageFileURL)) == bytes && warnings == 1, "failed delete lost PNG or did not warn")
        try executeSQL("DROP TRIGGER fail_delete")
        remove()
        let after = try db.loadAll()
        try check(!store.items.contains { $0.id == image.id } && !after.contains { $0.id == image.id }, "retry failed")
        try check(after.contains { $0.id == other.id && $0.pinned }, "removed a favorite")
        if mode == "single-delete" { _ = store.undeleteLast(); store.flush() }
        try check(FileManager.default.fileExists(atPath: image.imageFileURL.path) == (mode == "single-delete"), "wrong PNG lifetime")
    default: throw CheckFailure(message: "unknown case")
    }
}
