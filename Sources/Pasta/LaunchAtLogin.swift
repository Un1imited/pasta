import RustSearch

enum LaunchAtLogin {
    static var isEnabled: Bool { pasta_login_enabled() }
    static func set(_ enabled: Bool) { pasta_login_set(enabled) }
}
