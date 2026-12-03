import AppKit

// This executable never starts clipboard monitoring or sends a paste shortcut.
let home = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].standardizedFileURL
precondition(support.path == home.appendingPathComponent("Library/Application Support").path)
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let store = ClipboardStore()
if let mode = CommandLine.arguments.dropFirst(2).first {
    if mode.hasPrefix("consistency-") {
        do {
            try verifyConsistency(String(mode.dropFirst("consistency-".count)), store: store, home: home, support: support)
            print("PASS", mode)
            exit(0)
        } catch { print("FAIL", mode, error); exit(1) }
    }
    let ids = store.items.map { $0.id.uuidString }
    let json = support.appendingPathComponent("Pasta/history.json")
    switch mode {
    case "failed-migration":
        precondition(store.migrationFailed && ids.isEmpty && FileManager.default.fileExists(atPath: json.path))
        precondition(!FileManager.default.fileExists(atPath: json.appendingPathExtension("v2.bak").path))
    case "restored-migration":
        precondition(!store.migrationFailed && ids.count == 2)
        let text = store.items.first { $0.kind == .text }!
        precondition(store.rtfData(for: text.id) == Data([0, 42, 255]))
        precondition(store.items.first { $0.kind == .image }!.imageBytes == Data([1, 2, 3]))
        precondition(FileManager.default.fileExists(atPath: json.appendingPathExtension("v2.bak").path))
    case "expired-with-ocr":
        store.flush()
        let db = HistoryDB(url: support.appendingPathComponent("Pasta/history.db"))!
        let rows = try db.loadAll()
        precondition(rows.count == 1 && rows[0].kind == .image && store.pendingOCR.contains(rows[0].id))
    default: fatalError("unknown fixture")
    }
    exit(0)
}
precondition(store.count == 0 && !store.dbUnavailable)
let a = ClipItem(kind: .image, imageData: Data([9, 8, 7]))
let b = ClipItem(kind: .image, imageData: Data([9, 8, 6]))
store.add(a)
store.add(b)
store.flush()
let stored = try HistoryDB(url: support.appendingPathComponent("Pasta/history.db"))!.loadAll()
precondition(stored.count == 2 && stored.allSatisfy { $0.storedImageByteCount == 3 })
// Drain the main-queue completions before copying again, so the candidates are disk-backed.
let flushedBy = Date().addingTimeInterval(5)
while store.items.contains(where: { $0.imageData != nil }) && Date() < flushedBy {
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
}
precondition(store.items.allSatisfy { $0.imageData == nil && $0.imageByteCount == 3 })
store.add(ClipItem(kind: .image, imageData: Data([9, 8, 7])))
precondition(store.items.map(\.id) == [a.id, b.id])
store.clear()
store.flush()
print("Persisted image sizes round-tripped; same-size images remained distinct, identical bytes reused the original ID.")
store.add(ClipItem(kind: .text, text: "剪贴板验收"))
store.add(ClipItem(kind: .text, text: "另一条记录"))
// Force an image write failure even when the test account can bypass chmod.
let image = ClipItem(kind: .image, imageData: Data([1, 2, 3]))
try FileManager.default.createDirectory(at: image.imageFileURL, withIntermediateDirectories: false)
var writeFailed = false
store.onPersistenceFailure = { writeFailed = true }
store.add(image)
store.flush()
let deadline = Date().addingTimeInterval(5)
while !writeFailed && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
precondition(writeFailed && store.items.first?.imageBytes == image.imageData)
let checkDB = HistoryDB(url: support.appendingPathComponent("Pasta/history.db"))!
let saved = try checkDB.loadAll()
precondition(!saved.contains { $0.id == image.id })
store.delete(id: image.id)
store.flush()
print("Image write failure preserved the in-memory bytes and created no database row.")
let panel = HistoryPanelController(store: store)
panel.show()
func fields(_ view: NSView) -> [NSTextField] {
    (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(fields)
}
func visibleFields() -> [NSTextField] {
    app.windows.filter(\.isVisible).compactMap(\.contentView).flatMap(fields)
}
func waitFor(_ predicate: () -> Bool) {
    let deadline = Date().addingTimeInterval(5)
    while !predicate() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    precondition(predicate())
}
waitFor { visibleFields().contains { $0.stringValue == "2 条" } }
let input = visibleFields().first { $0.isEditable }!
input.stringValue = "jtb"
panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: input))
waitFor { visibleFields().contains { $0.stringValue == "1 条" } }
// Send events to this isolated AppKit process only.
func command(_ key: UInt16, _ characters: String) {
    let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
                                 timestamp: ProcessInfo.processInfo.systemUptime,
                                 windowNumber: input.window!.windowNumber, context: nil,
                                 characters: characters, charactersIgnoringModifiers: characters,
                                 isARepeat: false, keyCode: key)!
    app.sendEvent(event)
}
let matchedID = store.items.first { $0.text == "剪贴板验收" }!.id
command(35, "p")
waitFor { store.items.contains { $0.id == matchedID && $0.pinned } }
input.stringValue = ""
panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: input))
waitFor { visibleFields().contains { $0.stringValue == "2 条" } }
command(124, "\u{F703}")
waitFor { visibleFields().contains { $0.stringValue == "1 条" } }
command(51, "\u{7F}")
waitFor { store.items.count == 1 && !store.items.contains { $0.id == matchedID } }
command(6, "z")
waitFor { store.items.contains { $0.id == matchedID && $0.pinned } &&
    visibleFields().contains { $0.stringValue == "1 条" } }
command(35, "p")
waitFor { store.items.allSatisfy { !$0.pinned } }
command(123, "\u{F702}")
waitFor { visibleFields().contains { $0.stringValue == "2 条" } }
print("Keyboard pin, favorites tab, delete, undo, unpin and history tab preserved the selected record.")
panel.hide()
precondition(!panel.isVisible)
let archive = home.appendingPathComponent("history.zip")
try store.exportBackup(to: archive)
store.clear()
precondition(store.count == 0)
let added = try store.importBackup(from: archive)
precondition(added == 2 && store.count == 2)
precondition(Set(store.items.compactMap(\.text)) == ["剪贴板验收", "另一条记录"])
print("Backup export, clear, and import restored both text records.")
print("Panel opened, rendered two records, matched one pinyin result and closed.")

// Import one pending and one recognized image with the two text records.
let missingOCR = ClipItem(kind: .image, imageData: Data([4, 5, 6]))
let recognized = ClipItem(kind: .image, imageData: Data([6, 5, 4]))
store.add(missingOCR)
store.add(recognized)
store.flush()
waitFor { store.pendingOCR.isEmpty }
checkDB.updateOCR(id: recognized.id, text: "发票")
try store.exportBackup(to: archive)
store.clear()
store.flush()
let restoredCount = try store.importBackup(from: archive)
precondition(restoredCount == 4 && store.pendingOCR == [missingOCR.id])
print("Imported images queued OCR only for the missing text.")
