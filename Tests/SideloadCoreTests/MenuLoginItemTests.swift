import Foundation
import Testing

@testable import SideloadCore

/// A login item whose status follows register and unregister the way `SMAppService` does, and which records the calls.
private final class FakeLoginService: LoginItemService {
    var status: LoginItemStatus
    /// What `register` leaves the status as when it succeeds.
    var statusAfterRegister: LoginItemStatus = .enabled
    var failure: (any Error)?
    private(set) var calls: [String] = []

    init(_ status: LoginItemStatus) { self.status = status }

    func register() throws {
        calls.append("register")
        if let failure { throw failure }
        status = statusAfterRegister
    }

    func unregister() throws {
        calls.append("unregister")
        if let failure { throw failure }
        status = .notRegistered
    }
}

private final class FakeChoice: LoginItemChoiceStore {
    var wantsOpenAtLogin: Bool
    init(_ wants: Bool) { wantsOpenAtLogin = wants }
}

private struct Refused: LocalizedError {
    var errorDescription: String? { "Operation not permitted\nsecond line" }
}

@Suite("menu open at login")
struct MenuLoginItemTests {
    private func item(
        _ status: LoginItemStatus, chosen: Bool = false
    ) -> (MenuLoginItem, FakeLoginService, FakeChoice) {
        let service = FakeLoginService(status)
        let choice = FakeChoice(chosen)
        return (MenuLoginItem(service: service, store: choice), service, choice)
    }

    @Test(
        "the row follows what macOS says",
        arguments: [
            (LoginItemStatus.enabled, true, true, false),
            (.notRegistered, false, true, false),
            (.requiresApproval, true, true, true),
            (.notFound, false, true, false),
        ])
    func rowFollowsStatus(
        status: LoginItemStatus, isOn: Bool, isEnabled: Bool, asksApproval: Bool
    ) {
        let toggle = item(status).0.toggle()
        #expect(toggle.isOn == isOn)
        #expect(toggle.isEnabled == isEnabled)
        #expect((toggle.settingsLabel != nil) == asksApproval)
        #expect((toggle.note == LoginItemToggle.approvalNote) == asksApproval)
        #expect(toggle.error == nil)
    }

    @Test(
        "turning it on registers once when nothing is registered (or macOS reports notFound), and never again when it already is; the choice is saved",
        arguments: [
            (LoginItemStatus.notRegistered, ["register"]), (.notFound, ["register"]),
            (.requiresApproval, []), (.enabled, []),
        ])
    func turnOn(status: LoginItemStatus, calls: [String]) {
        let (login, service, choice) = item(status)
        let toggle = login.set(true)
        #expect(service.calls == calls)
        #expect(choice.wantsOpenAtLogin)
        #expect(toggle.isOn && toggle.error == nil)
    }

    @Test("turning it off unregisters and remembers the choice")
    func turnOff() {
        let (login, service, choice) = item(.enabled, chosen: true)
        let toggle = login.set(false)
        #expect(service.calls == ["unregister"])
        #expect(!choice.wantsOpenAtLogin)
        #expect(!toggle.isOn && toggle.error == nil)
    }

    @Test(
        "turning it on when macOS needs the owner's approval shows the note and the settings button"
    )
    func turnOnNeedsApproval() {
        let (login, service, choice) = item(.notRegistered)
        service.statusAfterRegister = .requiresApproval
        let toggle = login.set(true)
        #expect(choice.wantsOpenAtLogin)
        #expect(toggle.isOn)
        #expect(toggle.note == LoginItemToggle.approvalNote)
        #expect(toggle.settingsLabel == LoginItemToggle.settingsButton)
    }

    @Test(
        "a failed change shows a short message, keeps the saved choice and does not crash",
        arguments: [
            (true, LoginItemStatus.notRegistered, false), (true, .notFound, false),
            (false, .enabled, true),
        ])
    func failedChange(on: Bool, status: LoginItemStatus, chosen: Bool) {
        let (login, service, choice) = item(status, chosen: chosen)
        service.failure = Refused()
        let toggle = login.set(on)
        #expect(choice.wantsOpenAtLogin == chosen)
        #expect(toggle.isOn == (status == .enabled))
        let error = toggle.error ?? ""
        #expect(
            error.hasPrefix(
                "Couldn't turn \(on ? "on" : "off") Open at login: Operation not permitted"))
        #expect(!error.contains("second line"))
    }

    @Test(
        "turning it off when nothing is registered only forgets the choice (unregister would throw)",
        arguments: [LoginItemStatus.notRegistered, .notFound]
    )
    func offWhenNotRegistered(status: LoginItemStatus) {
        let (login, service, choice) = item(status, chosen: true)
        _ = login.set(false)
        #expect(service.calls.isEmpty)
        #expect(!choice.wantsOpenAtLogin)
    }

    @Test(
        "launch: a chosen login item that macOS lost is registered once",
        arguments: [LoginItemStatus.notRegistered, .notFound])
    func reconcileRegisters(lost: LoginItemStatus) {
        let (login, service, _) = item(lost, chosen: true)
        let toggle = login.reconcileAtLaunch()
        #expect(service.calls == ["register"])
        #expect(toggle.isOn)
    }

    @Test(
        "launch: nothing is asked when it is already enabled, awaiting approval, or not chosen",
        arguments: [
            (LoginItemStatus.enabled, true), (.requiresApproval, true),
            (.notRegistered, false), (.enabled, false), (.requiresApproval, false),
        ])
    func reconcileLeavesAlone(status: LoginItemStatus, chosen: Bool) {
        let (login, service, choice) = item(status, chosen: chosen)
        _ = login.reconcileAtLaunch()
        #expect(service.calls.isEmpty)
        #expect(choice.wantsOpenAtLogin == chosen)
    }

    @Test("launch: a failed register is shown once, not retried, and the choice stays")
    func reconcileFailure() {
        let (login, service, choice) = item(.notRegistered, chosen: true)
        service.failure = Refused()
        let toggle = login.reconcileAtLaunch()
        #expect(service.calls == ["register"])
        #expect(choice.wantsOpenAtLogin)
        #expect(toggle.error?.hasPrefix("Couldn't turn on Open at login:") == true)
    }
}
