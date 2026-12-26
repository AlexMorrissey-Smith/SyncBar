import AppKit
import Observation

/// Live state of one row.
struct AccountStatus {
    var state: SyncState = .unknown
    var menuBarText: String?
    /// Live byte counts, while files transfer.
    var transfer: TransferProgress?
    var snapshot: FileProviderSnapshot?
    var snapshotDate: Date?
    /// A short message shown under the status, e.g. after a failed panel open.
    var note: String?
}

@MainActor
@Observable
final class AppModel {
    static let pollInterval: TimeInterval = 3
    static let discoveryInterval: TimeInterval = 30

    private(set) var accounts: [Account] = []
    private(set) var statuses: [Account.ID: AccountStatus] = [:]
    private(set) var isTrusted = MenuBarItems.isTrusted
    let preferences = Preferences()
    let iconHider = IconHider()

    /// Called after every refresh so the status item can update its icon.
    @ObservationIgnored var onUpdate: (() -> Void)?

    @ObservationIgnored private var items: [MenuBarItem] = []
    @ObservationIgnored private var pidInstances: [pid_t: String] = [:]
    @ObservationIgnored private let dumps = DumpRunner()
    @ObservationIgnored private let transfers = TransferMonitor()
    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private var lastDiscovery = Date.distantPast
    @ObservationIgnored private var launchDumpsDone = false

    /// Accounts in the user's order, without hidden ones.
    var visibleAccounts: [Account] {
        preferences.ordered(accounts).filter { !preferences.isHidden($0) }
    }

    private var visibleStates: [SyncState] {
        visibleAccounts.map { statuses[$0.id]?.state ?? .unknown }
    }

    var combinedState: CombinedState { CombinedState(visibleStates) }

    /// The menu bar icon's tooltip.
    var tooltip: String { combinedState.tooltip(for: visibleStates) }

    func start() {
        MenuBarItems.limitTimeouts()
        iconHider.switchOnLeftovers(among: SyncApp.featured)
        refresh()
        pollTimer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        Task { await runLaunchDumps() }
    }

    // MARK: - Refresh

    @ObservationIgnored private var isScanning = false

    /// Starts a refresh, unless one is still waiting for a busy app.
    func refresh() {
        guard !isScanning else { return }
        isScanning = true
        Task {
            await performRefresh()
            isScanning = false
        }
    }

    private func performRefresh() async {
        isTrusted = MenuBarItems.isTrusted
        if Date().timeIntervalSince(lastDiscovery) > Self.discoveryInterval || accounts.isEmpty {
            accounts = AccountDiscovery.discover()
            preferences.register(accounts)
            transfers.watch(Set(accounts.filter { $0.fileProviderDomain != nil }.map(\.folderURL)))
            lastDiscovery = Date()
        }

        let bundleIDs = Set(accounts.map(\.app.bundleID))
        let scan = isTrusted ? await MenuBarItems.scan(bundleIDs: bundleIDs) : MenuBarItems.Scan()
        // A busy app did not answer: keep its last known item, so its row
        // does not flicker to "Status unknown".
        items = scan.items + items.filter { scan.unanswered.contains($0.pid) }
        updateOneDrivePIDs()
        updateStatuses()
        updateHiding(unanswered: scan.unanswered)
        onUpdate?()
    }

    private func updateStatuses() {
        for account in accounts {
            var status = statuses[account.id] ?? AccountStatus()
            status.menuBarText = menuBarItem(for: account)?.text
            status.transfer = transfers.transfer(in: account.folderURL)
            status.state = StateCombiner.state(
                isRunning: process(for: account) != nil,
                menuBarText: status.menuBarText,
                transfer: status.transfer,
                snapshot: status.snapshot,
                snapshotDate: status.snapshotDate
            )
            statuses[account.id] = status

            // A hidden row needs no details, and a dump is expensive.
            guard !preferences.isHidden(account) else { continue }

            // Dump while sign-in is needed (only a dump tells when that is
            // over), or when the menu bar item gives no usable
            // text (none while hidden, or only the app's name). Keying this on
            // the text rather than the combined state keeps the snapshot fresh
            // instead of letting it expire first. DumpRunner limits each
            // domain to once a minute.
            let fastState = status.menuBarText.map(StatusTextParser.state(from:)) ?? .unknown
            let fastSourceMissing = fastState == .unknown && status.state != .appNotRunning
            if launchDumpsDone, status.state == .needsSignIn || fastSourceMissing, let domain = account.fileProviderDomain {
                Task { await runDump(domain, for: account.id) }
            }
        }
    }

    @ObservationIgnored private var lastHidingLog = ""

    private func updateHiding(unanswered: Set<pid_t>) {
        let shown = Set(visibleAccounts.map(\.app.bundleID))
        // Without Accessibility SyncBar cannot open the apps' panels, so
        // their own icons must stay reachable.
        let targets = preferences.hideOriginalIcons && isTrusted ? shown : []
        let present = Set(items.compactMap(\.bundleID))
        iconHider.update(targets: targets, itemsPresent: present)
        if isTrusted {
            // Checked per account, because one of OneDrive's two processes
            // can lose its item while the other keeps it. A process that did
            // not answer may well have one.
            let missing = visibleAccounts.filter { account in
                guard let pid = process(for: account)?.processIdentifier else { return false }
                return !unanswered.contains(pid) && menuBarItem(for: account) == nil
            }
            iconHider.repairMissingItems(apps: shown, missing: Set(missing.map(\.app.bundleID)))
        }

        // Log only when something changes, so the file stays small.
        let line = "trusted=\(isTrusted) targets=\(targets.sorted()) present=\(present.sorted()) "
            + "hidden=\(iconHider.hidden.sorted()) error=\(iconHider.lastError ?? "none")"
        if line != lastHidingLog {
            lastHidingLog = line
            Log.write("hiding: " + line)
        }
    }

    private func runLaunchDumps() async {
        // The first refresh finds the accounts.
        while accounts.isEmpty, lastDiscovery == .distantPast { try? await Task.sleep(for: .milliseconds(50)) }
        for account in visibleAccounts {
            guard let domain = account.fileProviderDomain else { continue }
            await runDump(domain, for: account.id)
        }
        launchDumpsDone = true
    }

    private func runDump(_ domain: String, for id: Account.ID) async {
        guard let snapshot = await dumps.dump(domain) else { return }
        statuses[id, default: AccountStatus()].snapshot = snapshot
        statuses[id, default: AccountStatus()].snapshotDate = Date()
        updateStatuses()
        onUpdate?()
    }

    private func updateOneDrivePIDs() {
        let live = Set(SyncApp.oneDrive.runningInstances.map(\.processIdentifier))
        pidInstances = pidInstances.filter { live.contains($0.key) }
        for pid in live where pidInstances[pid] == nil {
            if let instance = OneDriveInstances.instance(forPID: pid) { pidInstances[pid] = instance }
        }
    }

    // MARK: - Matching

    /// The running process that serves an account.
    func process(for account: Account) -> NSRunningApplication? {
        let running = account.app.runningInstances
        if let instance = account.oneDriveInstance {
            if let match = running.first(where: { pidInstances[$0.processIdentifier] == instance }) { return match }
            // Lock file not readable: only trust a single process.
            return pidInstances.isEmpty && running.count == 1 ? running.first : nil
        }
        return running.first
    }

    func menuBarItem(for account: Account) -> MenuBarItem? {
        let candidates = items.filter { $0.bundleID == account.app.bundleID }
        if account.oneDriveInstance != nil {
            guard let pid = process(for: account)?.processIdentifier else { return nil }
            return candidates.first { $0.pid == pid }
        }
        return candidates.first
    }

    // MARK: - Actions

    /// Accounts whose panel is being opened right now.
    @ObservationIgnored private var opening = Set<Account.ID>()

    /// Opens the app's own menu bar panel, as if its icon had been clicked.
    func openPanel(for account: Account) async {
        // A second click while the app is still opening its panel would
        // press the item again and close it.
        guard opening.insert(account.id).inserted else { return }
        defer { opening.remove(account.id) }
        // First try the app's own AXExtrasMenuBar item. It still answers while
        // the icon is switched off, and the app opens its panel under where
        // the icon would be, so nothing has to appear in the menu bar.
        if let process = process(for: account),
           let item = await MenuBarItems.extrasItem(pid: process.processIdentifier, bundleID: account.app.bundleID) {
            Log.write("open \(account.title) \(account.detail): pressing extras item of pid \(process.processIdentifier)")
            if let window = await MenuBarItems.press(item) {
                Log.write("open \(account.title): opened at \(NSStringFromRect(window.frame)) without revealing")
                await placeUnderIcon(window, force: false)
                setNote(nil, for: account)
                return
            }
            Log.write("open \(account.title): extras press opened nothing; revealing the icon")
        }

        let window = await iconHider.withRevealed(account.app.bundleID) { [self] in
            // Re-scan: a revealed item is a fresh AX element.
            // A freshly drawn item can ignore the first press, so try twice.
            for attempt in 1...2 {
                let found = await MenuBarItems.scan(bundleIDs: [account.app.bundleID]).items
                items = items.filter { $0.bundleID != account.app.bundleID } + found
                if let item = menuBarItem(for: account), let window = await MenuBarItems.press(item) {
                    // The panel is open; a new click may press again.
                    opening.remove(account.id)
                    return window
                }
                Log.write("open \(account.title): revealed press \(attempt) opened nothing")
                try? await Task.sleep(for: .milliseconds(700))
            }
            return nil
        }
        if let window {
            Log.write("opened \(account.app.name) panel at \(NSStringFromRect(window.frame))")
            setNote(nil, for: account)
            refresh()
            return
        }
        if !isTrusted {
            setNote("SyncBar needs Accessibility access to open \(account.app.name)", for: account)
        } else if !isRunning(account) {
            setNote("\(account.app.name) isn't running. Right-click to launch it.", for: account)
        } else if menuBarItem(for: account) == nil {
            setNote("\(account.app.name) has no menu bar icon. Right-click to quit it, then launch it again.", for: account)
        } else {
            setNote("\(account.app.name) didn't open its menu. Try again.", for: account)
        }
    }

    /// SyncBar's own icon in screen coordinates (top-left origin), kept up to
    /// date by the status item controller.
    @ObservationIgnored var iconFrame: CGRect?

    /// An item whose icon is switched off can report a parked position, so
    /// its panel opens off screen or in a corner. Move such a panel under
    /// SyncBar's icon; `force` moves it anyway (apps whose item is parked).
    /// Classic menus (Dropbox) cannot be moved.
    ///
    /// Some apps (OneDrive) put their panel back at the parked position just
    /// after it appears, undoing a move made too early. The window's real
    /// frame is therefore checked after each move, and the move repeated.
    /// Once moved again, OneDrive re-anchors the panel at its icon's real
    /// position, which is on screen too.
    private func placeUnderIcon(_ window: MenuBarItems.OpenedWindow, force: Bool) async {
        // Screens use a bottom-left origin, `iconFrame` a top-left one.
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
        guard let icon = iconFrame,
              let screen = NSScreen.screens.first(where: {
                  $0.frame.contains(CGPoint(x: icon.midX, y: primaryTop - icon.midY))
              }) ?? NSScreen.main else { return }
        let width = screen.frame.width
        // Only a panel that is off every screen is moved (OneDrive parks it
        // at the bottom left); app windows and classic menus (Dropbox, which
        // reports a frame just above the screen) stay where they are.
        let top = NSScreen.screens.first?.frame.maxY ?? screen.frame.maxY
        let screens = NSScreen.screens.map {
            CGRect(x: $0.frame.minX, y: top - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height)
        }
        func misplaced(_ frame: CGRect) -> Bool {
            let visible = frame.insetBy(dx: 0, dy: max(0, frame.height / 2 - 20))
            return !screens.contains { $0.intersects(visible) }
        }
        guard force || misplaced(window.frame) else { return }
        let x = min(max(icon.midX - window.frame.width / 2, screen.frame.minX + 8),
                    screen.frame.minX + width - window.frame.width - 8)
        var current = window
        for attempt in 1...6 {
            let moved = MenuBarItems.move(current, to: CGPoint(x: x, y: icon.maxY + 6))
            try? await Task.sleep(for: .milliseconds(250))
            guard let frame = MenuBarItems.currentFrame(of: current) else {
                Log.write("open: panel closed while being moved")
                return
            }
            current = MenuBarItems.OpenedWindow(number: current.number, pid: current.pid, frame: frame)
            Log.write("open: move \(attempt) (\(moved)): panel now at \(NSStringFromRect(frame))")
            if !misplaced(frame) { return }
        }
        Log.write("open: panel is still off screen after moving it")
    }

    func openFolder(for account: Account) {
        NSWorkspace.shared.open(account.folderURL)
    }

    func launchApp(for account: Account) {
        guard let url = account.app.appURL else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: SyncApp.launchConfiguration(for: account.app.bundleID))
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.refresh() }
    }

    /// Quits every process of the account's app (both OneDrive accounts share
    /// one app), force-quitting stragglers after 15 seconds, then launches it again.
    func restartApp(for account: Account) {
        let running = account.app.runningInstances
        Task {
            await AppRelauncher.relaunch(running, fallbackURL: account.app.appURL)
            try? await Task.sleep(for: .seconds(3))
            refresh()
        }
    }

    func quitApp(for account: Account) {
        process(for: account)?.terminate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.refresh() }
    }

    func isRunning(_ account: Account) -> Bool { process(for: account) != nil }

    private func setNote(_ note: String?, for account: Account) {
        statuses[account.id, default: AccountStatus()].note = note
        guard note != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            if self?.statuses[account.id]?.note == note { self?.statuses[account.id]?.note = nil }
        }
    }
}
