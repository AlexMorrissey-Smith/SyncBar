import Foundation
import Testing
@testable import SyncBar

private func fixture(_ name: String) throws -> String {
    let bundle = Bundle(for: BundleToken.self)
    let url = try #require(bundle.url(forResource: name, withExtension: "txt"))
    return try String(contentsOf: url, encoding: .utf8)
}

private final class BundleToken {}

@Suite struct FileProviderDumpParserTests {
    @Test func idleRealDumpIsUpToDate() throws {
        let snapshot = FileProviderDumpParser.parse(try fixture("idle-nextcloud"))
        #expect(snapshot.isAlive)
        #expect(snapshot.needsAuth == false)
        #expect(snapshot.errorCount == 0)
        #expect(snapshot.upload == nil)
        #expect(snapshot.download == nil)
        #expect(snapshot.impliedState == .upToDate)
    }

    @Test func syncingDumpReportsByteProgress() {
        let dump = """
        domain: 9 (Example)
         \u{1B}[33m alive (945) via ExtensionKit\u{1B}[39m for:
              needs-auth:     no
              errors:         0
        sync engine state:
            + upload progress: <gprogress:NSProgressFileOperationKindUploading pp:<NSProgress: 0x1> / Fraction completed: 0.2500 / Completed: 250 of 1000 url:<FPFS>/x>
            + download progress: <gprogress:NSProgressFileOperationKindDownloading pp:<NSProgress: 0x2> / Fraction completed: 0.5000 / Completed: 500 of 1000 url:<FPFS>/x>
        """
        let snapshot = FileProviderDumpParser.parse(dump)
        #expect(snapshot.isAlive)
        #expect(snapshot.upload == TransferProgress(completedBytes: 250, totalBytes: 1000))
        #expect(snapshot.download == TransferProgress(completedBytes: 500, totalBytes: 1000))
        #expect(snapshot.activeTransfer == TransferProgress(completedBytes: 750, totalBytes: 2000))
        #expect(snapshot.impliedState == .syncing(fraction: 0.375))
    }

    @Test func needsAuthWins() {
        let dump = """
         alive (1) via ExtensionKit for:
              needs-auth:     yes
              errors:         2
            + upload progress: <gprogress: Completed: 1 of 10 url:x>
            + download progress: <gprogress: url:x>
        """
        let snapshot = FileProviderDumpParser.parse(dump)
        #expect(snapshot.needsAuth == true)
        #expect(snapshot.errorCount == 2)
        #expect(snapshot.impliedState == .needsSignIn)
    }

    @Test func errorsWithoutAuthProblemAreErrors() {
        let dump = """
              needs-auth:     no
              errors:         3
        """
        #expect(FileProviderDumpParser.parse(dump).impliedState == .error("3 File Provider errors"))
    }

    @Test func idleExtensionIsUpToDate() {
        let dump = """
              needs-auth:     no
              errors:         0
            + upload progress: <gprogress:NSProgressFileOperationKindUploading url:x>
            + download progress: <gprogress:NSProgressFileOperationKindDownloading url:x>
        """
        let snapshot = FileProviderDumpParser.parse(dump)
        #expect(!snapshot.isAlive)
        #expect(snapshot.impliedState == .upToDate)
    }

    @Test func missingDomainNeedsSignIn() {
        let dump = """
        6 providers, filtered by 'com.google.drivefs.fpext/g{26}6'
        + stale spotlight domains: none
        == action operation engine ==
        0 operations
        """
        var parser = FileProviderDumpParser()
        dump.split(separator: "\n").forEach { parser.consume(String($0)) }
        #expect(parser.finish()?.impliedState == .needsSignIn)
    }

    @Test func truncatedDumpIsNil() {
        var parser = FileProviderDumpParser()
        parser.consume("6 providers, filtered by 'x/y'")
        parser.consume("domain: y (z)")
        #expect(parser.finish() == nil)
    }

    @Test func emptyDumpIsUnknown() {
        let dump = """
            + upload progress: <gprogress:NSProgressFileOperationKindUploading url:x>
            + download progress: <gprogress:NSProgressFileOperationKindDownloading url:x>
        """
        #expect(FileProviderDumpParser.parse(dump).impliedState == .unknown)
    }

    @Test func completedTransfersAreNotActive() {
        let dump = """
         alive (1) via ExtensionKit for:
            + upload progress: <gprogress: Completed: 10 of 10 url:x>
            + download progress: <gprogress: Completed: 0 of 0 url:x>
        """
        #expect(FileProviderDumpParser.parse(dump).impliedState == .upToDate)
    }

    @Test func parserStopsAfterSyncEngineHeader() {
        var parser = FileProviderDumpParser()
        parser.consume("    + upload progress: <gprogress: url:x>")
        #expect(!parser.isComplete)
        parser.consume("    + download progress: <gprogress: url:x>")
        #expect(parser.isComplete)
        // Later item lines must not change the result.
        parser.consume("      needs-auth:     yes")
        #expect(parser.snapshot.needsAuth == nil)
    }
}

@Suite struct StatusTextParserTests {
    @Test(arguments: [
        ("OneDrive — Contoso\nBacked up and synced", SyncState.upToDate),
        ("macOS VFS for user@cloud.example.net: Last sync was successful.", .upToDate),
        ("Dropbox 230.4\nUp to date", .upToDate),
        ("OneDrive — Contoso\nSyncing 3 files", .syncing(fraction: nil)),
        ("Dropbox\nSyncing 42%", .syncing(fraction: 0.42)),
        ("Nextcloud: Syncing 3 of 12 (1 min left)", .syncing(fraction: 0.25)),
        ("OneDrive — Contoso\nPaused", .paused),
        ("Nextcloud: Sync is paused", .paused),
        ("OneDrive\nYou're not signed in", .needsSignIn),
        ("Nextcloud: Disconnected from server", .error(nil)),
        ("BetterDisplay", .unknown),
        ("Dropbox 283.4.6250", .unknown),
        ("macOS VFS for jamie@example.net: Sync is running.", .syncing(fraction: nil)),
        ("macOS VFS for error@example.net:8080: Last sync was successful.", .upToDate),
        ("~/Nextcloud: Preparing for sync.", .syncing(fraction: nil)),
        ("Account synchronization is disabled", .paused),
        ("OneDrive — Contoso\nSigning in…", .message("Signing in")),
        ("macOS VFS for jamie@example.net: Undefined state.", .message("Undefined state")),
        ("OneDrive — Contoso\nUploading 2 files · 1.5 GB of 6 GB", .syncing(fraction: 0.25)),
        ("OneDrive — Contoso\nUploading 2 files · 500 MB of 2 GB", .syncing(fraction: 0.25)),
        ("Dropbox\nSyncing 12.5%", .syncing(fraction: 0.125)),
        ("OneDrive — Design Institute\nBacked up and synced", .upToDate),
        ("macOS VFS for jamie@design-institute.example: Last sync was successful.", .upToDate),
        ("macOS VFS for terror@example.net: Last sync was successful.", .upToDate),
        ("OneDrive — Error Paused Ltd\nBacked up and synced", .upToDate),
        ("OneDrive — Contoso\nSign in", .needsSignIn),
        ("macOS VFS for jamie@example.net: An error was encountered.", .error(nil)),
        ("OneDrive — Contoso\nUploading files (0%)", .syncing(fraction: 0)),
        ("Dropbox\nSyncing 1,500 of 3,000 files", .syncing(fraction: 0.5)),
    ])
    func mapsMenuBarText(text: String, expected: SyncState) {
        #expect(StatusTextParser.state(from: text) == expected)
    }
}

@Suite struct AccountSubtitleTests {
    @Test(arguments: [
        ("cloud.example.net-Jamie-Lee", "Jamie-Lee on cloud.example.net"),
        ("jamie@cloud.example.net", "jamie on cloud.example.net"),
        ("Nextcloud", nil),
    ])
    func nextcloudSubtitle(detail: String, expected: String?) {
        let account = Account(id: "x", app: .nextcloud, folderURL: URL(filePath: "/tmp"), detail: detail)
        #expect(account.subtitle == expected)
    }
}

@Suite struct StateCombinerTests {
    private let half = TransferProgress(completedBytes: 50, totalBytes: 100)

    @Test func liveBytesGiveTheFraction() {
        let text = "macOS VFS for jamie@example.net: Sync is running."
        #expect(StateCombiner.state(isRunning: true, menuBarText: text, transfer: half, snapshot: nil, snapshotDate: nil)
            == .syncing(fraction: 0.5))
        #expect(StateCombiner.state(isRunning: true, menuBarText: nil, transfer: half, snapshot: nil, snapshotDate: nil)
            == .syncing(fraction: 0.5))
    }

    @Test func oldDumpDoesNotReplaceTheAppsPercentage() {
        let snapshot = FileProviderSnapshot(isAlive: true, upload: TransferProgress(completedBytes: 9, totalBytes: 10))
        #expect(StateCombiner.state(isRunning: true, menuBarText: "OneDrive — Contoso\nUploading files (19%)",
                                    snapshot: snapshot, snapshotDate: Date()) == .syncing(fraction: 0.19))
    }

    @Test func appsOwnVerdictBeatsALeftoverTransfer() {
        #expect(StateCombiner.state(isRunning: true, menuBarText: "Dropbox 1.0\nUp to date", transfer: half,
                                    snapshot: nil, snapshotDate: nil) == .upToDate)
    }

    @Test func finishedTransfersAreLeftOut() {
        let done = TransferProgress(completedBytes: 10, totalBytes: 10)
        #expect(TransferProgress.combined([done]) == nil)
        #expect(TransferProgress.combined([done, half, half]) == TransferProgress(completedBytes: 100, totalBytes: 200))
    }

    @Test(arguments: [(0.0, "Syncing 0%"), (0.29, "Syncing 29%"), (0.999, "Syncing 99%"), (1.0, "Syncing 99%")])
    func percentageNeverReaches100WhileSyncing(fraction: Double, label: String) {
        #expect(SyncState.syncing(fraction: fraction).label == label)
    }
}

@Suite struct CombinedTooltipTests {
    @Test(arguments: [
        ([SyncState](), "SyncBar: no accounts"),
        ([.upToDate, .upToDate], "SyncBar: everything up to date"),
        ([.upToDate, .appNotRunning], "SyncBar: 1 of 2 up to date"),
        ([.upToDate, .syncing(fraction: nil)], "SyncBar: syncing"),
    ])
    func tooltip(states: [SyncState], expected: String) {
        #expect(CombinedState(states).tooltip(for: states) == expected)
    }
}

@Suite struct HideRetryTests {
    @Test(arguments: [(1, 600.0), (2, 1200.0), (3, 2400.0), (20, 14400.0)])
    func delayDoublesUpToFourHours(failures: Int, expected: Double) {
        #expect(IconHider.hideRetryDelay(afterFailures: failures) == expected)
    }
}

@Suite struct AccountDiscoveryTests {
    @Test(arguments: [
        ("Dbfs_Business2", "Business2"), ("Dbfs_Personal", "Personal"), ("Personal", "Personal"),
        ("OneDrive - Personal Trainers", nil), ("OneDrive - Contoso", nil),
    ])
    func oneDriveInstanceFromDomain(domainID: String, expected: String?) {
        #expect(OneDriveInstances.instance(namedBy: domainID) == expected)
    }

    @Test func nextcloudConfigLabelGivesSubtitle() throws {
        let config = """
        [Accounts]
        0\\url=https://cloud.example.net
        0\\dav_user=jamie
        0\\Folders\\1\\localPath=/Users/jamie/Nextcloud/
        """
        let folder = try #require(AccountDiscovery.parseNextcloudConfig(config).first)
        #expect(folder.localPath == "/Users/jamie/Nextcloud")
        let account = Account(id: "x", app: .nextcloud, folderURL: URL(filePath: "/tmp"), detail: folder.label)
        #expect(account.subtitle == "jamie on cloud.example.net")
    }

    @Test func googleDriveFolderDetail() {
        #expect(AccountDiscovery.detail(forFolder: "GoogleDrive-jamie@example.com", app: .googleDrive) == "jamie@example.com")
        #expect(AccountDiscovery.app(forProvider: "com.google.drivefs.fpext") == .googleDrive)
    }

    @Test func dropboxInfoListsPersonalFolderFirst() {
        let json = """
        {"business": {"path": "/Users/jamie/Acme Dropbox/Jamie", "is_team": true},
         "personal": {"path": "/Users/jamie/Dropbox", "is_team": false}}
        """
        #expect(AccountDiscovery.parseDropboxInfo(Data(json.utf8)) == ["/Users/jamie/Dropbox", "/Users/jamie/Acme Dropbox/Jamie"])
    }

    @Test(arguments: ["", "[]", "{}", #"{"personal": {}}"#, #"{"personal": {"path": ""}}"#])
    func dropboxInfoWithoutFoldersIsEmpty(json: String) {
        #expect(AccountDiscovery.parseDropboxInfo(Data(json.utf8)).isEmpty)
    }
}
