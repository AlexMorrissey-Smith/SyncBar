import AppKit

/// Hides the sync apps' own menu bar icons by switching them off in macOS's
/// "Allow in the Menu Bar" settings, and briefly switches one back on when
/// SyncBar needs to open that app's panel.
///
/// Rules, from what macOS 27.3 does:
/// - Only hide an app once it is running and has created its status item.
///   An app that launches while switched off never creates one.
/// - When a hidden app quits, switch it back on right away, so its next
///   launch creates an item again.
/// - When SyncBar quits, switch everything it hid back on.
/// - The switches outlive SyncBar. After a crash or a forced restart, apps
///   can launch while still switched off and so have no item; SyncBar
///   switches them on and relaunches them (see `repairMissingItems`).
@MainActor
final class IconHider {
    /// Bundle IDs SyncBar has switched off.
    private(set) var hidden = Set<String>() {
        didSet { UserDefaults.standard.set(hidden.sorted(), forKey: Self.hiddenKey) }
    }
    /// Remembers what SyncBar switched off, for `switchOnLeftovers`.
    private static let hiddenKey = "switchedOffApps"
    /// Bundle IDs currently shown so their panel can open.
    private var revealed = Set<String>()
    private(set) var lastError: String?
    private var terminationObserver: NSObjectProtocol?

    init() {
        terminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard let id = app?.bundleIdentifier else { return }
            MainActor.assumeIsolated {
                // OneDrive runs one process per account; wait until all are gone.
                guard let self, !Self.isRunning(id) else { return }
                self.hideRetries[id] = nil
                if self.hidden.contains(id) { self.show([id]) }
            }
        }
    }

    /// Brings the hidden set in line with what should be hidden.
    /// - Parameters:
    ///   - targets: apps whose icons should be hidden (empty to show all).
    ///   - itemsPresent: apps that currently have a status item.
    func update(targets: Set<String>, itemsPresent: Set<String>) {
        let toShow = hidden.subtracting(targets)
        if !toShow.isEmpty { show(toShow) }
        if targets.isEmpty, hidden.isEmpty {
            // Hiding is off: forget old failures, so that switching it on
            // again tries every app at once.
            hideRetries = [:]
            lastError = nil
            needsFullDiskAccess = false
        }

        let toHide = targets
            .subtracting(hidden)
            .subtracting(revealed)
            .filter { itemsPresent.contains($0) && Self.isRunning($0) && canTryHiding($0) }
        if !toHide.isEmpty { hide(toHide) }
    }

    // MARK: - Repair

    /// When each app was first seen running without a menu bar item, in
    /// system uptime, which stands still while the Mac sleeps. With wall
    /// time, one missed reading before sleep would look like hours.
    private var missingSince: [String: TimeInterval] = [:]
    private var lastRepair: [String: Date] = [:]
    private var repairCount: [String: Int] = [:]
    /// How long an app must run, and miss its item, before SyncBar relaunches
    /// it. Covers apps that are still starting and brief AX hiccups.
    private static let repairGrace: TimeInterval = 15
    /// The same for an app SyncBar has hidden. Its item normally stays
    /// readable through the app's own `AXExtrasMenuBar`; it goes missing when
    /// the app replaced its process while switched off, as an update does.
    private static let hiddenRepairGrace: TimeInterval = 60
    private static let repairInterval: TimeInterval = 10 * 60
    /// Relaunches per app per SyncBar session, so an app that never shows an
    /// item is not relaunched over and over.
    private static let maxRepairs = 2

    /// Switches on apps left switched off by a SyncBar that did not quit
    /// cleanly. One with an item is hidden again by `update`, one without is
    /// relaunched by `repairMissingItems`. Apps the user switched off in
    /// System Settings are left alone, except the first time after an update
    /// from a version that did not record what it switched off.
    func switchOnLeftovers(among ids: Set<String>) {
        let recorded = UserDefaults.standard.stringArray(forKey: Self.hiddenKey).map(Set.init)
        guard let states = try? NativeIconVisibility.allowedStates() else { return }
        let off = (recorded ?? ids).filter { states[$0] == false }
        guard !off.isEmpty else { return }
        Log.write("hiding: \(off.sorted()) were switched off at launch; switching them on")
        do {
            try NativeIconVisibility.setAllowed(true, for: off)
            hidden = []
        } catch {
            report(error)
        }
    }

    /// An app that starts while switched off never creates its menu bar
    /// item, so SyncBar can neither read its status nor open its panel, and
    /// switching it on later does not bring the item back. A featured app
    /// (which always has an item) that runs without one is relaunched;
    /// `update` hides it again once its item exists.
    /// - Parameters:
    ///   - apps: bundle IDs of the apps SyncBar shows rows for.
    ///   - missing: those of them with a process that has no status item.
    func repairMissingItems(apps: Set<String>, missing: Set<String>) {
        let now = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        for id in apps {
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            guard !running.isEmpty, missing.contains(id), !revealed.contains(id),
                  SyncApp.featured.contains(id),
                  repairCount[id, default: 0] < Self.maxRepairs
            else {
                missingSince[id] = nil
                continue
            }
            let since = missingSince[id] ?? uptime
            missingSince[id] = since
            let started = running.compactMap(\.launchDate).max() ?? .distantPast
            let grace = hidden.contains(id) ? Self.hiddenRepairGrace : Self.repairGrace
            guard uptime - since >= grace,
                  now.timeIntervalSince(started) >= Self.repairGrace,
                  now.timeIntervalSince(lastRepair[id] ?? .distantPast) >= Self.repairInterval
            else { continue }

            lastRepair[id] = now
            missingSince[id] = nil
            repairCount[id, default: 0] += 1
            // Make sure it is switched on (it may have been switched off by
            // hand), so the relaunched app creates its item.
            do { try NativeIconVisibility.setAllowed(true, for: [id]) } catch { report(error); continue }
            hidden.remove(id)
            Log.write("repair: \(id) has no menu bar item (launched while switched off?); relaunching it")
            Task { await AppRelauncher.relaunch(running) }
        }
    }

    func showAll() {
        if !hidden.isEmpty { show(hidden) }
    }

    func isHidden(_ bundleID: String) -> Bool { hidden.contains(bundleID) }

    /// Shows an app's icon, waits for its item to be drawn, runs `open`, and
    /// lets `update` hide the icon again once the opened panel or menu closes.
    func withRevealed(_ bundleID: String, open: () async -> MenuBarItems.OpenedWindow?) async -> MenuBarItems.OpenedWindow? {
        guard hidden.contains(bundleID) else {
            Log.write("\(bundleID) not hidden, pressing directly")
            return await open()
        }
        Log.write("revealing \(bundleID)")

        revealed.insert(bundleID)
        show([bundleID])
        // Give MenuBarAgent time to draw the item before pressing it; a press
        // on an undrawn item reports success and does nothing.
        try? await Task.sleep(for: .milliseconds(400))
        let drawn = await waitForAgentItem(bundleID, timeout: .milliseconds(1500))
        Log.write("\(bundleID) item drawn: \(drawn)")

        let window = await open()
        Log.write("\(bundleID) opened window: \(window.map { NSStringFromRect($0.frame) } ?? "none")")
        if let window {
            while MenuBarItems.isOnScreen(window) {
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
        // Not hidden here: the app may have quit meanwhile, and one that
        // starts while switched off gets no item. `update` checks for that.
        revealed.remove(bundleID)
        return window
    }

    // MARK: - Private

    @discardableResult
    private func waitForAgentItem(_ bundleID: String, timeout: Duration) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            if await MenuBarItems.drawnBundleIDs().contains(bundleID) { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    private static func isRunning(_ bundleID: String) -> Bool {
        // An app that has just quit can still be listed.
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).contains { !$0.isTerminated }
    }

    /// Apps that stayed drawn after being switched off, for example when
    /// MenuBarAgent stops applying switches after a long uptime. SyncBar
    /// switches such apps back on and tries again later, waiting longer after
    /// each failure. (Restarting MenuBarAgent to force the change was tried,
    /// but it could drop every app's menu bar item.)
    private var hideRetries: [String: (failures: Int, next: Date)] = [:]

    private func canTryHiding(_ id: String) -> Bool {
        hideRetries[id].map { Date() >= $0.next } ?? true
    }

    /// Wait after the given number of failures: 10 minutes, doubling up to 4 hours.
    nonisolated static func hideRetryDelay(afterFailures failures: Int) -> TimeInterval {
        min(10 * 60 * pow(2, Double(max(failures, 1) - 1)), 4 * 60 * 60)
    }

    /// Counts how often each app was hidden, so that a check started by an
    /// earlier hide does not judge a later one.
    private var hideCounts: [String: Int] = [:]

    private func verifyHidden(_ ids: Set<String>) {
        for id in ids { hideCounts[id, default: 0] += 1 }
        let counts = hideCounts
        Task { @MainActor [weak self] in
            // Some apps take a few seconds to drop their item.
            try? await Task.sleep(for: .seconds(4))
            let allDrawn = await MenuBarItems.drawnBundleIDs()
            guard let self else { return }
            let checked = ids.intersection(self.hidden).subtracting(self.revealed)
                .filter { self.hideCounts[$0] == counts[$0] }
            for id in checked.subtracting(allDrawn) { self.hideRetries[id] = nil }
            let drawn = checked.intersection(allDrawn)
            guard !drawn.isEmpty else { return }
            for id in drawn {
                let failures = (self.hideRetries[id]?.failures ?? 0) + 1
                self.hideRetries[id] = (failures, Date() + Self.hideRetryDelay(afterFailures: failures))
            }
            Log.write("hiding: \(drawn.sorted()) still drawn after switching off; showing them and trying again later")
            self.show(drawn)
        }
    }

    private func hide(_ ids: Set<String>) {
        do {
            // Apps macOS does not track yet are skipped; leave them out of
            // `hidden` so a later update tries again.
            let switchedOff = try NativeIconVisibility.setAllowed(false, for: ids)
            guard !switchedOff.isEmpty else { return }
            hidden.formUnion(switchedOff)
            verifyHidden(switchedOff)
            lastError = nil
            needsFullDiskAccess = false
        } catch {
            report(error)
        }
    }

    /// True when hiding failed because SyncBar lacks Full Disk Access.
    private(set) var needsFullDiskAccess = false

    private func report(_ error: Error) {
        needsFullDiskAccess = (error as? NativeIconVisibility.Failure) == .noFullDiskAccess
        lastError = needsFullDiskAccess
            ? "SyncBar needs Full Disk Access to change menu bar settings."
            : "Can't change menu bar settings (\(error))."
    }

    private func show(_ ids: Set<String>) {
        do {
            try NativeIconVisibility.setAllowed(true, for: ids)
            hidden.subtract(ids)
            lastError = nil
            needsFullDiskAccess = false
        } catch {
            report(error)
        }
    }
}

/// Quits every process of an app and launches it again.
enum AppRelauncher {
    /// Quits `running` (force-quitting stragglers after 15 seconds, so that
    /// an app in the middle of a sync can finish quitting properly) and
    /// relaunches the app in the background.
    @MainActor
    static func relaunch(_ running: [NSRunningApplication], fallbackURL: URL? = nil) async {
        let url = running.first?.bundleURL ?? fallbackURL
        running.forEach { $0.terminate() }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(15)
        while running.contains(where: { !$0.isTerminated }), clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(200))
        }
        running.filter { !$0.isTerminated }.forEach { $0.forceTerminate() }
        try? await Task.sleep(for: .seconds(1))
        guard let url else { return }
        let bundleID = running.first?.bundleIdentifier ?? Bundle(url: url)?.bundleIdentifier
        _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: SyncApp.launchConfiguration(for: bundleID))
    }
}
