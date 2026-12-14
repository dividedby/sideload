import Foundation
import Observation
import SideloadCore

/// What "Run doctor" is doing (the result shows inline in the panel).
enum DoctorState: Equatable {
    case idle
    case running
    case done(DoctorSummary)
}

/// The panel's one view model (design section 12). No timers: the snapshot loads at launch, when the panel opens and on
/// "Check status now". Local files fill the panel at once; `devicectl list devices` (about 1 to 2 s) then settles the
/// device cards, which say "checking…" until it answers. Each visible device's app list is then read once
/// (`MenuAppsCache`: at launch, on "Check status now", and on an open only when the last attempt is 5 minutes old), one
/// device after the other, repainting after each. The update check (`MenuUpdates.check`, the one network call the panel
/// makes on its own, at most one metadata GET per approved installed source and only when the 6 h cadence allows) runs as a
/// task of its own once the device reads are done, one at a time, and repaints when it ends.
@MainActor @Observable
final class MenuModel {
    private(set) var panel: MenuPanel = .loading
    private(set) var doctor: DoctorState = .idle
    private(set) var actionState: MenuActionState = .idle
    /// The "Open at login" row; nil when the model has no login item (tests, a build that has none).
    private(set) var loginToggle: LoginItemToggle?
    private let loginItem: MenuLoginItem?

    let services: Services
    private(set) var loadTask: Task<Void, Never>?
    private var doctorTask: Task<Void, Never>?
    /// Bumped by every `runDoctor` and `cancelDoctor`: only the latest run may write its result.
    private var doctorGeneration = 0
    private var lastLoadFinished: Date?
    /// "Check status now" arrived while a load was running.
    private var pendingForce = false
    private var apps = MenuAppsCache()
    private let steps: MenuActionSteps
    private var actionTask: Task<Void, Never>?
    /// The update check, one at a time; cancelled on shutdown.
    private(set) var updateTask: Task<Void, Never>?
    /// Bumped when a check starts and when an action cancels one: only the latest check may write its result.
    private var updateGeneration = 0
    /// The running check is a "Check status now".
    private var updateForced = false
    /// "Check status now" arrived while a check ran or an action held it off: one forced check runs once that ends.
    private var pendingUpdateForce = false
    /// What the checks of this session listed; `MenuLoader.panel` lays it over `updates.json`.
    private var checked: [String: MenuUpstream] = [:]
    /// Add device: the one `devicectl list devices` the picker is waiting for.
    private var pickerTask: Task<Void, Never>?
    /// Bumped when a look starts and when the picker closes: only the latest look may write its result.
    private var pickerGeneration = 0
    /// Add app: the second confirm a successful fetch opened, held until the fetch task has ended.
    private var proceed: MenuAction?
    /// Bumped when an action starts: a load that began earlier must not write anything after it.
    private var loadGeneration = 0
    /// The last local read, so the icon can be redrawn (`renewing`) without reading again.
    private var lastLocal: MenuLoader.Local?
    /// Local reads started, and the number of the one `lastLocal` came from: a read that started earlier than the stored one
    /// is stale and never replaces it, however late it resumes.
    private var localReads = 0
    private var localStored = 0
    /// How the files are read off the main actor; tests swap it to order two reads.
    private let readLocal: @Sendable (Services) async -> MenuLoader.Local

    /// Panel-open events can arrive in bursts; a load that finished this recently is not repeated.
    private static let openDebounce: TimeInterval = 2

    init(
        services: Services = .live(), steps: MenuActionSteps = MenuActionSteps(),
        loginItem: MenuLoginItem? = nil,
        readLocal: @escaping @Sendable (Services) async -> MenuLoader.Local = { services in
            await Task.detached { MenuLoader.loadLocal(services) }.value
        }
    ) {
        self.services = services
        self.steps = steps
        self.loginItem = loginItem
        loginToggle = loginItem?.toggle()
        self.readLocal = readLocal
    }

    /// At launch: puts back a login item the owner chose (`MenuLoginItem.reconcileAtLaunch`).
    func reconcileLoginItem() {
        guard let loginItem else { return }
        loginToggle = loginItem.reconcileAtLaunch()
    }

    /// The owner flips "Open at login".
    func setOpenAtLogin(_ on: Bool) {
        guard let loginItem else { return }
        loginToggle = loginItem.set(on)
    }

    /// Reads macOS's state again when the panel opens (the owner may have allowed or removed the item in System Settings),
    /// keeping the last error until the next change.
    func refreshLoginItem() {
        guard let loginItem else { return }
        loginToggle = loginItem.toggle(error: loginToggle?.error)
    }

    /// Takes the number of a local read about to start (start order, not finish order, says which read is newer).
    private func beginLocalRead() -> Int {
        localReads += 1
        return localReads
    }

    /// Stores a finished read unless a later-started one is already stored, and returns the newest read either way.
    private func storeLocal(_ read: MenuLoader.Local, number: Int) -> MenuLoader.Local {
        if number > localStored {
            localStored = number
            lastLocal = read
        }
        return lastLocal ?? read
    }

    /// An action's command is running (until its post-result work is done too).
    var actionBusy: Bool { actionTask != nil }

    var configPath: String { services.home.config }
    var homePath: String { services.home.home }

    /// `force` is the explicit "Check status now"; a panel-open event passes false. Does nothing while an action runs: its
    /// own end re-reads the device it changed.
    func reload(force: Bool = false) {
        if actionTask != nil { return }
        if loadTask != nil {
            // A running load may hold a read up to 5 minutes old: the owner's explicit check runs once it ends.
            if force { pendingForce = true }
            return
        }
        if !force, let last = lastLoadFinished,
            services.clock.now().timeIntervalSince(last) < Self.openDebounce
        {
            return
        }
        let generation = loadGeneration
        loadTask = Task { [services] in
            let number = beginLocalRead()
            let read = await readLocal(services)
            guard generation == loadGeneration else { return }
            // A redraw after a config write may have stored a newer read while this one was on its way: the load goes on
            // from the newest, so its paints and the `config` it probes with never carry the older files.
            let local = storeLocal(read, number: number)
            panel = MenuLoader.firstPaint(local, cache: apps, checked: checked)
            if case .ready(let inputs) = local {
                let probe = await MenuLoader.probeDevices(services, saved: inputs.config)
                guard generation == loadGeneration else { return }
                apps.remember(probe)
                let visible = MenuLoader.visibleAliases(inputs.config, probe: probe)
                apps.retain(visible)
                // Every device still to be read says so at once, not when its turn comes; one with an earlier answer keeps
                // showing it while it is read again.
                let due = visible.filter {
                    apps.needsRead($0, force: force, now: services.clock.now())
                }
                for alias in due where apps.entries[alias] == nil { apps.set(alias, .checking) }
                panel = MenuLoader.panel(
                    lastLocal ?? local, probe: probe, apps: apps.entries, checked: checked)
                for alias in due {
                    let read = await MenuLoader.readApps(
                        services, alias: alias, prefix: inputs.config.bundleIdPrefix)
                    guard generation == loadGeneration else { return }
                    apps.set(alias, read)
                    panel = MenuLoader.panel(
                        lastLocal ?? local, probe: probe, apps: apps.entries, checked: checked)
                }
                // A lend or return by the lab can land while the reads run: draw once more from the ledger as it is now.
                let freshNumber = beginLocalRead()
                let freshRead = await readLocal(services)
                guard generation == loadGeneration else { return }
                let fresh = storeLocal(freshRead, number: freshNumber)
                panel = MenuLoader.panel(fresh, probe: probe, apps: apps.entries, checked: checked)
            }
            lastLoadFinished = services.clock.now()
            loadTask = nil
            if case .ready = local { checkUpdates(force: force) }
            if pendingForce {
                pendingForce = false
                reload(force: true)
            }
        }
    }

    /// The update check, after the device reads: one at a time, not started while an action runs (the action's end checks
    /// again: a reload after it, or `finishAction` for a fetch stage, which reloads nothing) and cancelled when one starts.
    /// `MenuUpdates.check` decides by its own cadence whether any source is asked at all, so a panel open within 6 h of the
    /// last check makes no request; `force` ("Check status now") keeps only the 5-minute floor. A forced check that finds one
    /// running, or an action, is not dropped: it runs once, forced, when that is over (as for a load).
    private func checkUpdates(force: Bool) {
        guard updateTask == nil, actionTask == nil else {
            if force { pendingUpdateForce = true }
            return
        }
        let force = force || pendingUpdateForce
        pendingUpdateForce = false
        updateGeneration += 1
        let generation = updateGeneration
        updateForced = force
        updateTask = Task { [services] in
            let listed = await MenuUpdates.check(services, force: force)
            // Replaced by an action's start: that check says nothing, and a later one may already be running.
            guard generation == updateGeneration else { return }
            updateTask = nil
            // A shut-down check says nothing either.
            guard !Task.isCancelled else { return }
            if !listed.isEmpty {
                checked.merge(listed) { _, new in new }
                if actionTask == nil, loadTask == nil { repaint(renewing: false) }
            }
            if pendingUpdateForce { checkUpdates(force: true) }
        }
    }

    // MARK: actions

    /// Opens the inline confirm for `action`. Nothing runs. Ignored while an action runs or when the action is not
    /// available in the current panel.
    func request(_ action: MenuAction) {
        guard actionTask == nil, let snapshot = actionSnapshot else { return }
        guard let prompt = MenuActions.prompt(for: action, in: snapshot, now: services.clock.now())
        else { return }
        closePicker()
        actionState = .confirming(action, prompt)
    }

    /// The owner's click on the confirm button. The action is checked again against the panel as it is now.
    func confirm() {
        guard actionTask == nil, case .confirming(let action, let shown) = actionState else {
            return
        }
        guard let snapshot = actionSnapshot else {
            actionState = .finished(.notRun("The panel is not loaded."))
            return
        }
        // Only what the owner saw may run: the confirm is worked out again from the panel as it is now.
        let prompt: MenuPrompt
        switch MenuActions.reconfirm(action, shown: shown, in: snapshot, now: services.clock.now())
        {
        case .run(let same): prompt = same
        case .show(let changed):
            actionState = .confirming(action, changed)
            return
        case .blocked(let reason):
            actionState = .finished(.notRun(reason))
            return
        }
        // A load in flight must not write over the action's state or store a read cut short by it. The fetch of Add app
        // changes neither the device nor the ledger, so it leaves the load alone and the panel stays current for stage 2; so
        // does a setting that only writes config.
        if !action.leavesDeviceReadAlone {
            loadGeneration += 1
            loadTask?.cancel()
            loadTask = nil
            pendingForce = false
        }
        // The check is network and writes `updates.json`; it does not run beside an action. A forced one runs again after it.
        if updateTask != nil {
            if updateForced { pendingUpdateForce = true }
            updateGeneration += 1
            updateTask?.cancel()
            updateTask = nil
        }
        actionState = .running(
            label: prompt.runningLabel, cancellable: MenuActions.cancellable(action),
            cancelling: false)
        if case .renew = action { repaint(renewing: true) }
        actionTask = Task { [services, steps] in
            await MenuActionRunner.perform(
                action, renewApps: prompt.apps, services: services, steps: steps
            ) { outcome in
                await self.deliver(outcome)
            }
            finishAction(action)
        }
    }

    private func deliver(_ outcome: MenuActionOutcome) {
        if let next = outcome.proceed {
            // No result card: the fetched version goes straight to its approval confirm once the task ends.
            proceed = next
            return
        }
        actionState = .finished(outcome)
    }

    /// The command and its post-result work are done: forget what was read of the device and read it again at once.
    private func finishAction(_ action: MenuAction) {
        actionTask = nil
        if let next = proceed {
            // Stage 1 changed nothing on the device or in the ledger: the device cache stays and nothing reloads, or the
            // card would say "Checking apps…" and the second confirm could not open.
            proceed = nil
            openApproval(next)
            // A blocked approval reloads, and that load checks.
            if case .confirming = actionState { checkUpdates(force: false) }
            return
        }
        // A fetch that failed, was busy or was cancelled changed nothing either: no reload follows, so the check the action held
        // off runs now.
        if action.isFetchStage {
            checkUpdates(force: false)
            return
        }
        // What is left that leaves the device read alone is the auto-renew setting in `config.json`: the cache stays and the card
        // shows the new setting. (A fetch above redraws nothing, so the two ends differ.)
        if action.leavesDeviceReadAlone {
            redrawConfig()
            checkUpdates(force: false)
            return
        }
        invalidateAndReload(action)
    }

    /// Reads the local files again and draws them over what the last load learned of the devices (no `devicectl`). A load that
    /// is still running paints from `lastLocal` too, so its later repaints carry the new setting; there is nothing to defer.
    private func redrawConfig() {
        Task { [services] in
            let number = beginLocalRead()
            let read = await readLocal(services)
            // An action that started meanwhile reads the files itself when it ends.
            guard actionTask == nil else { return }
            _ = storeLocal(read, number: number)
            repaint(renewing: false)
        }
    }

    private func openApproval(_ action: MenuAction) {
        actionState = .idle
        request(action)
        if case .confirming = actionState { return }
        // The panel moved on while the fetch ran (a device went away, a slot was taken): say why, and read the device again.
        actionState = .finished(
            .notRun(MenuActions.blockedReason(action, in: panelSnapshot, now: services.clock.now()))
        )
        invalidateAndReload(action)
    }

    /// Forgets what was read of the action's device and reads it again at once.
    private func invalidateAndReload(_ action: MenuAction) {
        apps.invalidate(action.device)
        repaint(renewing: false)
        lastLoadFinished = nil
        reload()
    }

    private var panelSnapshot: MenuSnapshot? {
        if case .loaded(let snapshot) = panel { return snapshot }
        return nil
    }

    /// The panel actions are checked against; on first run, one with no devices, so Add device can save the first.
    private var actionSnapshot: MenuSnapshot? { panel.actionSnapshot(now: services.clock.now()) }

    // MARK: Add device

    /// Add device… takes a click once the panel has read the config.
    var canAddDevice: Bool { controlsEnabled && actionSnapshot != nil }

    /// The aliases the picker's field may not use.
    var savedAliases: [String] { actionSnapshot?.devices.map(\.alias) ?? [] }

    /// Opens the picker and lists the devices. Read-only: nothing is saved until the confirm.
    func openAddDevice() {
        guard canAddDevice else { return }
        findDevices()
    }

    /// Also the picker's Check again.
    func findDevices() {
        guard actionTask == nil else { return }
        pickerTask?.cancel()
        pickerGeneration += 1
        let generation = pickerGeneration
        actionState = .addingDevice(.looking)
        pickerTask = Task { [services] in
            let found = await MenuAddDevice.find(services)
            guard generation == pickerGeneration else { return }
            pickerTask = nil
            actionState = .addingDevice(found)
        }
    }

    /// The picker's Continue: opens the save confirm for this device and alias.
    func chooseDevice(_ candidate: MenuDeviceCandidate, alias: String) {
        guard case .addingDevice = actionState else { return }
        request(.saveDevice(alias: MenuAddDevice.trimmedAlias(alias), candidate: candidate))
    }

    // MARK: Add source

    /// Add source… takes a click once the panel has read the config. It needs no device, so it is open on first run too.
    var canAddSource: Bool { controlsEnabled && actionSnapshot != nil }

    /// Opens the address field. Nothing is read until Continue.
    func openAddSource() {
        guard canAddSource else { return }
        closePicker()
        actionState = .addingSource(.entering(url: "", problem: nil))
    }

    /// The field's Continue: the one read-only preview (`MenuSourceAdd.preview`, the same core `source add` runs). It ends at the
    /// confirm, at the list of an index's apps, or back at the field with why it stopped. Cancel closes it (and the request).
    func previewSource(url raw: String) {
        guard case .addingSource = actionState, actionTask == nil else { return }
        let url = MenuSourceAdd.trimmedURL(raw)
        guard MenuSourceAdd.urlProblem(url) == nil else { return }
        pickerTask?.cancel()
        pickerGeneration += 1
        let generation = pickerGeneration
        actionState = .addingSource(.looking(url: url))
        pickerTask = Task { [services] in
            let step = await MenuSourceAdd.preview(services, url: url)
            guard generation == pickerGeneration else { return }
            pickerTask = nil
            applySourceStep(step, url: url)
        }
    }

    /// The list's Continue: the plan for this app of the index.
    func chooseSource(_ choices: MenuSourceChoices, _ choice: MenuSourceChoice) {
        guard case .addingSource(.choosing) = actionState, actionTask == nil else { return }
        applySourceStep(
            MenuSourceAdd.choose(choices, choice, services: services), url: choices.url)
    }

    /// The confirm's platform choice: the plan is made again from the same read (no new GET) and the confirm opens for it, so
    /// the bundle ID and confirm value shown are the ones the click passes.
    func chooseSourcePlatform(_ platform: String) {
        guard actionTask == nil,
            case .confirming(.addSource(let source), let shown) = actionState,
            shown.platformChoice?.selected != platform
        else { return }
        switch MenuSourceAdd.choosePlatform(source, platform, services: services) {
        case .confirm(let next):
            request(.addSource(next))
        case .failed(let issue):
            actionState = .finished(MenuActionOutcome.notRun(issue.message))
        case .choose:
            break
        }
    }

    private func applySourceStep(_ step: MenuSourceStep, url: String) {
        switch step {
        case .confirm(let plan):
            request(.addSource(plan))
            if case .confirming = actionState { return }
            actionState = .addingSource(
                .entering(
                    url: url,
                    problem: MenuActionOutcome.notRunIssue(MenuSourceAdd.panelNotReady)))
        case .choose(let choices): actionState = .addingSource(.choosing(choices))
        case .failed(let issue): actionState = .addingSource(.entering(url: url, problem: issue))
        }
    }

    // MARK: Remove source

    /// Remove source… takes a click when Add source… does.
    var canRemoveSource: Bool { canAddSource }

    /// Opens the list of the owner's sources (a read of `config.json`). Nothing is removed until the confirm.
    func openRemoveSource() {
        guard canRemoveSource else { return }
        closePicker()
        actionState = .removingSource(MenuSourceRemove.list(services))
    }

    /// The list's Continue: the preview of what goes and what stays, then the confirm.
    func chooseSourceToRemove(_ source: MenuRemovableSource) {
        guard case .removingSource(.choosing(let listed, _)) = actionState, actionTask == nil
        else { return }
        let issue: MenuIssue
        switch MenuSourceRemove.preview(services, app: source.app) {
        case .confirm(let removal):
            request(.removeSource(removal))
            if case .confirming = actionState { return }
            issue = MenuActionOutcome.notRunIssue(MenuSourceAdd.panelNotReady)
        case .failed(let failed):
            issue = failed
        }
        actionState = .removingSource(.choosing(listed, problem: issue))
    }

    private func closePicker() {
        pickerGeneration += 1
        pickerTask?.cancel()
        pickerTask = nil
    }

    func cancelAction() {
        guard case .running(let label, let cancellable, false) = actionState, cancellable else {
            return
        }
        actionState = .running(label: label, cancellable: cancellable, cancelling: true)
        actionTask?.cancel()
    }

    /// Quit and SIGTERM: Cancel's stop, plus the command's post-result work, which still runs after the result is shown or
    /// dismissed (the on-card Cancel is gone by then, so `cancelAction` alone would leave the task running until the kill).
    func cancelForShutdown() {
        updateTask?.cancel()
        pickerTask?.cancel()
        if case .running = actionState { cancelAction() } else { actionTask?.cancel() }
    }

    /// Closes the confirm or the result.
    func dismiss() {
        switch actionState {
        case .confirming, .finished: actionState = .idle
        case .addingDevice, .addingSource, .removingSource:
            closePicker()
            actionState = .idle
        case .idle, .running: break
        }
    }

    /// The controls take a click unless an action is being confirmed or run (a finished result is replaced by the next).
    var controlsEnabled: Bool {
        switch actionState {
        case .idle: true
        // A result is replaced by the next action, but not while the command's post-result work still runs.
        case .finished: actionTask == nil
        case .confirming, .running, .addingDevice, .addingSource, .removingSource: false
        }
    }

    func availability(_ action: MenuAction, in snapshot: MenuSnapshot) -> MenuAvailability {
        if !controlsEnabled { return .disabled(MenuActions.controlsBusy) }
        return MenuActions.availability(action, in: snapshot, now: services.clock.now())
    }

    /// A result's Retry, against the panel as it is now (it goes through the confirm, which checks again).
    func retryAvailability(_ action: MenuAction) -> MenuAvailability {
        guard let snapshot = actionSnapshot else { return .disabled("Panel not loaded") }
        return availability(action, in: snapshot)
    }

    func offers(for row: MenuAppRow, on card: MenuDeviceCard, in snapshot: MenuSnapshot)
        -> [MenuOffer]
    {
        MenuActions.rowOffers(row, card: card, snapshot: snapshot, now: services.clock.now()).map {
            offer in
            var offer = offer
            if !controlsEnabled { offer.availability = .disabled(MenuActions.controlsBusy) }
            return offer
        }
    }

    private func repaint(renewing: Bool) {
        guard let local = lastLocal else { return }
        panel = MenuLoader.panel(
            local, probe: apps.lastProbe ?? .checking, apps: apps.entries, renewing: renewing,
            checked: checked)
    }

    func runDoctor() {
        if doctor == .running { return }
        doctor = .running
        doctorGeneration += 1
        let generation = doctorGeneration
        doctorTask = Task { [services] in
            let summary = await DoctorSummary.run(services)
            // A cancelled (or replaced) run must not write over a newer one.
            guard generation == doctorGeneration else { return }
            doctor = .done(summary)
            doctorTask = nil
        }
    }

    func cancelDoctor() {
        doctorGeneration += 1
        doctorTask?.cancel()
        doctorTask = nil
        doctor = .idle
    }

    func dismissDoctor() {
        doctorGeneration += 1
        doctor = .idle
    }
}
