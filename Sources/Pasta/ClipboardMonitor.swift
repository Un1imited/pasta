import AppKit
import RustSearch

/// 轮询系统剪贴板（NSPasteboard 没有变更通知，只能轮询 changeCount）。
final class ClipboardMonitor {
    private let store: ClipboardStore
    private let pasteboard = NSPasteboard.general
    private var lastChangeCount: Int
    private var timer: Timer?

    init(store: ClipboardStore) {
        self.store = store
        self.lastChangeCount = pasteboard.changeCount
    }

    func start() {
        let t = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
            self?.poll()
        }
        t.tolerance = 0.1   // 允许系统合并定时器唤醒，省电
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// 我们自己往剪贴板写入时调用，避免把自己写入的内容又当成新历史。
    func suppressNextChange() {
        lastChangeCount = pasteboard.changeCount
    }

    private func poll() {
        guard pasteboard.changeCount != lastChangeCount else { return }
        lastChangeCount = pasteboard.changeCount
        readPasteboard()
    }

    private func readPasteboard() {
        var source = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        if source == Bundle.main.bundleIdentifier { source = nil }
        Capture.read(pasteboard, source: source, ignoreRemote: Settings.shared.ignoreRemoteClipboard,
                     ignored: Settings.shared.ignoredApps) { [weak self] kind, text, data in
            if kind < 2 {
                self?.store.add(ClipItem(kind: kind == 0 ? .text : .file, text: text,
                                         rtfData: data, sourceBundleID: source))
            } else if let data {
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let png: Data?
                    if kind == 2 { png = data }
                    else {
                        let raw = data as NSData
                        let ptr = withExtendedLifetime(raw) { pasta_to_png(Unmanaged.passUnretained(raw).toOpaque()) }
                        png = ptr.map { Unmanaged<NSData>.fromOpaque($0).takeRetainedValue() as Data }
                    }
                    guard let png else { return }
                    DispatchQueue.main.async { [weak self] in
                        self?.store.add(ClipItem(kind: .image, imageData: png, sourceBundleID: source))
                    }
                }
            }
        }
    }
}

/// The Rust capture callback borrows Cocoa objects only during this synchronous call.
final class Capture {
    typealias Callback = (UInt32, String?, Data?) -> Void
    private let callback: Callback
    private init(_ callback: @escaping Callback) { self.callback = callback }

    static func read(_ board: NSPasteboard, source: String?, ignoreRemote: Bool,
                     ignored: [String], callback: @escaping Callback) {
        let context = Capture(callback)
        let names = ignored as NSArray
        let origin = source as NSString?
        withExtendedLifetime((board, origin, names, context)) {
            pasta_capture(Unmanaged.passUnretained(board).toOpaque(), ignoreRemote,
                          origin.map { UnsafeRawPointer(Unmanaged.passUnretained($0).toOpaque()) },
                          Unmanaged.passUnretained(names).toOpaque(), Unmanaged.passUnretained(context).toOpaque()) {
                context, kind, text, data in
                guard let context else { return }
                let text = text.map { Unmanaged<NSString>.fromOpaque($0).takeUnretainedValue() as String }
                let data = data.map { Unmanaged<NSData>.fromOpaque($0).takeUnretainedValue() as Data }
                Unmanaged<Capture>.fromOpaque(context).takeUnretainedValue().callback(kind, text, data)
            }
        }
    }
}
