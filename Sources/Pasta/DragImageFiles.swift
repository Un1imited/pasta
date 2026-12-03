import Foundation

/// File URLs from a drag can be opened by the receiver after the session ends.
final class DragImageFiles {
    static let shared = DragImageFiles(root: FileManager.default.temporaryDirectory
        .appendingPathComponent("com.local.pasta.drag-images", isDirectory: true))
    private let queue = DispatchQueue(label: "com.local.pasta.drag-images", qos: .utility)
    private let root: URL
    private let fm = FileManager.default
    private let formatter = DateFormatter()

    init(root: URL) {
        self.root = root
        formatter.dateFormat = "yyyyMMdd-HHmmss"
    }

    func file(for item: ClipItem) throws -> URL {
        try queue.sync {
            let dir = root.appendingPathComponent(item.id.uuidString, isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            let files = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            for file in files where file.pathExtension == "png" {
                let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                if info.isRegularFile == true && info.isSymbolicLink != true {
                    try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: dir.path)
                    return dir.appendingPathComponent(file.lastPathComponent)
                }
            }
            guard let data = item.imageBytes else { throw CocoaError(.fileReadNoSuchFile) }
            let file = dir.appendingPathComponent("Pasta 图片 \(formatter.string(from: item.date)).png")
            try data.write(to: file, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return file
        }
    }

    func cleanup() {
        queue.async { [self] in
            let cutoff = Date().addingTimeInterval(-86400)
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
            guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys)) else { return }
            for dir in dirs where UUID(uuidString: dir.lastPathComponent) != nil {
                guard let info = try? dir.resourceValues(forKeys: keys), info.isDirectory == true,
                      info.isSymbolicLink != true, let date = info.contentModificationDate, date < cutoff else { continue }
                try? fm.removeItem(at: dir)
            }
        }
    }
}
