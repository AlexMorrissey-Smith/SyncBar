import Foundation

/// Maps the text a sync app exposes on its menu bar item (title, description,
/// help/tooltip, value) to a `SyncState`.
///
/// Known strings, as seen on macOS 27.3:
/// - OneDrive: "OneDrive — <org>\nBacked up and synced", "…\nSyncing…", "…\nPaused", "…\nSign in".
/// - Dropbox: "Dropbox <version>\nUp to date", "Syncing…".
/// - Nextcloud: "macOS VFS for <account>: Last sync was successful.", "Syncing …", "Sync is paused", "Disconnected …".
enum StatusTextParser {
    /// Needles match only at the start of a word, and "sign in" and "log in"
    /// only as whole words, because the text also holds the account's name:
    /// "Design Institute" contains "sign in" and "Terror Films" "error".
    static func state(from text: String) -> SyncState {
        let t = statusPart(of: text).lowercased()

        if t.containsAny("not signed in", "sign in", "signed out", "sign-in", "log in", "login required",
                         "reauthent", "re-authent", "credentials", "authentication")
        {
            return .needsSignIn
        }
        if t.containsAny("error", "can't sync", "cannot sync", "couldn't sync", "unable to sync", "sync failed",
                         "problem", "disconnected", "not connected", "conflict", "account is full",
                         "storage is full", "out of space", "blocked")
        {
            return .error(nil)
        }
        if t.containsAny("paused") {
            return .paused
        }
        if t.containsAny("syncing", "uploading", "downloading", "processing", "preparing", "indexing",
                         "updating", "sync in progress", "checking for changes", "looking for changes",
                         "starting", "connecting")
        {
            return .syncing(fraction: fraction(in: t))
        }
        if t.containsAny("up to date", "up-to-date", "backed up", "synced", "last sync was successful",
                         "sync was successful", "sync complete", "all files are")
        {
            return .upToDate
        }
        return .unknown
    }

    /// Drops OneDrive's first line, which is only the account's name, when a
    /// status follows it.
    private static func statusPart(of text: String) -> String {
        guard text.hasPrefix("OneDrive — ") || text.hasPrefix("OneDrive - ") else { return text }
        let lines = text.split(separator: "\n")
        guard let title = lines.first else { return text }
        let rest = lines.filter { $0 != title }
        return rest.isEmpty ? text : rest.joined(separator: "\n")
    }

    /// Finds "42%" or "3 of 10" in a status string.
    static func fraction(in text: String) -> Double? {
        if let m = text.firstMatch(of: /(\d{1,3})\s?%/), let pct = Double(m.1), pct <= 100 {
            return pct / 100
        }
        if let m = text.firstMatch(of: /([\d,]+)\s+of\s+([\d,]+)/),
           let a = Double(m.1.replacing(",", with: "")), let b = Double(m.2.replacing(",", with: "")), b > 0, a <= b
        {
            return a / b
        }
        return nil
    }
}

private extension String {
    func containsAny(_ needles: String...) -> Bool {
        needles.contains { needle in
            ranges(of: needle).contains { range in
                let startsWord = range.lowerBound == startIndex || !self[index(before: range.lowerBound)].isLetter
                guard needle.hasSuffix(" in") else { return startsWord }
                return startsWord && (range.upperBound == endIndex || !self[range.upperBound].isLetter)
            }
        }
    }
}
