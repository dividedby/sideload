import Foundation
import ServiceManagement
import SideloadCore

/// `SMAppService.mainApp` behind the core's `LoginItemService`: OS wiring only, the rules are `MenuLoginItem`.
struct SMLoginItemService: LoginItemService {
    private var service: SMAppService { .mainApp }

    var status: LoginItemStatus {
        switch service.status {
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notFound: .notFound
        case .notRegistered: .notRegistered
        @unknown default: .notFound
        }
    }

    func register() throws { try service.register() }
    func unregister() throws { try service.unregister() }

    /// Opens System Settings > General > Login Items & Extensions.
    static func openSettings() { SMAppService.openSystemSettingsLoginItems() }
}

/// The owner's choice in the app's own defaults domain (`io.github.dividedby.sideload.menu`), which survives a reinstall.
struct DefaultsLoginItemChoice: LoginItemChoiceStore {
    static let key = "openAtLogin"

    var wantsOpenAtLogin: Bool {
        get { UserDefaults.standard.bool(forKey: Self.key) }
        nonmutating set { UserDefaults.standard.set(newValue, forKey: Self.key) }
    }
}

extension MenuLoginItem {
    static var live: MenuLoginItem {
        MenuLoginItem(service: SMLoginItemService(), store: DefaultsLoginItemChoice())
    }
}
