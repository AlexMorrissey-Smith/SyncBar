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

@Suite struct AccountDiscoveryTests {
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
