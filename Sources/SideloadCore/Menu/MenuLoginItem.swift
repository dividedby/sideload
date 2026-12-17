import Foundation

/// Where macOS says the app's login item stands (the cases of `SMAppService.Status`, which only `SideloadMenu` imports).
public enum LoginItemStatus: Sendable, Equatable {
    case enabled
    case notRegistered
    /// Registered, but the owner has not allowed it yet in System Settings > General > Login Items & Extensions.
    case requiresApproval
    /// macOS has no record of the app as a login item. For an installed copy that has never registered this is what
    /// `SMAppService.mainApp` reports before the first `register()`, so it is treated like `notRegistered`.
    case notFound
}

/// The OS side of "Open at login"; `SideloadMenu` adapts `SMAppService.mainApp` to it, tests fake it.
public protocol LoginItemService {
    var status: LoginItemStatus { get }
    func register() throws
    func unregister() throws
}

/// The owner's saved choice, kept apart from macOS's own record because an ad-hoc signed app replaced on disk (the
/// local install) can lose its registration, and the choice is what says to put it back.
public protocol LoginItemChoiceStore {
    var wantsOpenAtLogin: Bool { get nonmutating set }
}

/// What the panel's "Open at login" row shows.
public struct LoginItemToggle: Equatable, Sendable {
    /// The switch position: macOS has the app registered (allowed or waiting for approval). It follows what
    /// `SMAppService.mainApp.status` reports, not the saved choice. Whether that status covers an item added by hand with "+"
    /// in System Settings is unverified.
    public var isOn: Bool
    /// The switch can be flipped.
    public var isEnabled: Bool
    /// A line under the switch: the approval prompt.
    public var note: String?
    /// The link-style button that opens Login Items settings (only while approval is pending).
    public var settingsLabel: String?
    /// The last failure, short; cleared by the next successful change.
    public var error: String?

    public static let label = "Open at login"
    public static let approvalNote =
        "Allow sideload in System Settings > General > Login Items & Extensions to finish."
    public static let settingsButton = "Open Login Items settings"
}

/// The rules for the "Open at login" toggle (design section 12). It is the owner's click, like every menu action: the app
/// registers a login item only when the owner flips the switch, or at launch to put back one the owner already chose.
public struct MenuLoginItem {
    private let service: any LoginItemService
    private let store: any LoginItemChoiceStore

    public init(service: any LoginItemService, store: any LoginItemChoiceStore) {
        self.service = service
        self.store = store
    }

    /// The row as macOS has it now.
    public func toggle(error: String? = nil) -> LoginItemToggle {
        switch service.status {
        case .enabled:
            LoginItemToggle(isOn: true, isEnabled: true, error: error)
        case .requiresApproval:
            LoginItemToggle(
                isOn: true, isEnabled: true, note: LoginItemToggle.approvalNote,
                settingsLabel: LoginItemToggle.settingsButton, error: error)
        case .notRegistered, .notFound:
            // `notFound` is what macOS reports for a never-registered app, so the switch must stay usable: flipping it on
            // is the only way to register.
            LoginItemToggle(isOn: false, isEnabled: true, error: error)
        }
    }

    /// The owner flips the switch. A failure leaves the saved choice as it was and shows a short message; nothing throws.
    public func set(_ on: Bool) -> LoginItemToggle {
        let status = service.status
        do {
            if on {
                if status != .enabled && status != .requiresApproval { try service.register() }
            } else if status == .enabled || status == .requiresApproval {
                // `unregister` on an app that is not registered (`notRegistered` or `notFound`) throws, so it is only asked
                // when there is one.
                try service.unregister()
            }
            store.wantsOpenAtLogin = on
            return toggle()
        } catch {
            let verb = on ? "turn on" : "turn off"
            return toggle(error: "Couldn't \(verb) Open at login: \(Self.short(error))")
        }
    }

    /// At launch: when the owner chose "on" and macOS no longer has the app registered, register it once. It never
    /// unregisters: with the choice off (or never made) it does nothing, so it never removes a login item the owner
    /// set up in System Settings. A pending approval is left to the owner (registering again would not grant it), and one failed attempt
    /// is shown, not retried until the next launch.
    public func reconcileAtLaunch() -> LoginItemToggle {
        guard store.wantsOpenAtLogin else { return toggle() }
        let status = service.status
        guard status != .enabled, status != .requiresApproval else { return toggle() }
        do {
            try service.register()
            return toggle()
        } catch {
            return toggle(error: "Couldn't turn on Open at login: \(Self.short(error))")
        }
    }

    /// The first line of the system's message, capped, so a long one cannot fill the panel.
    static func short(_ error: any Error) -> String {
        let text = (error as NSError).localizedDescription
        let line = text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? text
        return line.count > 120 ? String(line.prefix(120)) + "…" : line
    }
}
