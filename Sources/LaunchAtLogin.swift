import Combine
import Foundation
import ServiceManagement

@MainActor
final class LaunchAtLogin: ObservableObject {
    @Published private(set) var status = SMAppService.mainApp.status

    var isRegistered: Bool { status == .enabled || status == .requiresApproval }

    func refresh() { status = SMAppService.mainApp.status }

    func setEnabled(_ enabled: Bool) throws {
        refresh()
        guard enabled != isRegistered else { return }
        defer { refresh() }
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    // Opt-in integration check: use the signed .app; leave existing login items untouched.
    static func selfCheck() throws {
        let setting = LaunchAtLogin()
        guard setting.status == .notRegistered || setting.status == .notFound else {
            print("SKIP: login item already registered (status=\(setting.status.rawValue))")
            return
        }
        defer {
            if setting.isRegistered {
                do { try setting.setEnabled(false) } catch {
                    fputs("Login item cleanup failed: \(error.localizedDescription)\n", stderr)
                }
            }
        }
        try setting.setEnabled(true)
        guard setting.isRegistered else {
            throw NSError(
                domain: "AudioMixer.LoginItemCheck", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Registration did not persist"])
        }
        print("Registered login item (status=\(setting.status.rawValue))")
        try setting.setEnabled(true)
        try setting.setEnabled(false)
        try setting.setEnabled(false)
        guard setting.status == .notRegistered || setting.status == .notFound else {
            throw NSError(
                domain: "AudioMixer.LoginItemCheck", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Unregistration did not persist"])
        }
        print("PASS: login item registration, repeated enable/disable, unregistration")
    }
}
