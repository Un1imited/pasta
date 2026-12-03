import Foundation
import RustSearch

final class HotKey {
    private var handle: OpaquePointer?
    private var callback: (() -> Void)?
    func setCallback(_ action: @escaping () -> Void) {
        callback = action
        guard handle == nil else { return }
        handle = pasta_hotkey_new({ user in
            guard let user else { return }
            Unmanaged<HotKey>.fromOpaque(user).takeUnretainedValue().callback?()
        }, Unmanaged.passUnretained(self).toOpaque())
    }
    func update(keyCode: UInt32, modifiers: UInt32) {
        guard let handle else { return }
        let status = pasta_hotkey_bind(handle, keyCode, modifiers)
        if status != 0 { NSLog("Pasta: 注册快捷键失败 (%d)", status) }
    }
    deinit { pasta_hotkey_drop(handle) }
}
