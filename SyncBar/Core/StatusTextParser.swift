import Foundation

/// Maps the text a sync app exposes on its menu bar item (title, description,
/// help/tooltip, value) to a `SyncState`.
///
/// Known strings, as seen on macOS 27.3:
/// - OneDrive: "OneDrive — <org>\nBacked up and synced", "…\nSyncing…", "…\nPaused", "…\nSign in".
///   Others from its resources: "Uploading files (19%)", "Processing changes",
///   "Looking for changes", "Signing in", "OneDrive is offline".
/// - Dropbox: "Dropbox <version>\nUp to date", "Syncing…".
/// - Nextcloud: "macOS VFS for <account>: Last sync was successful.", "…: Sync is running.",
///   "Syncing 3 of 12 (1 minute left)", "Preparing for sync.", "Sync is paused.",
///   "Account synchronization is disabled", "Disconnected …" (folderman.cpp, owncloudgui.cpp).
enum StatusTextParser {
    /// Needles match only at the start of a word, and "sign in" and "log in"
    /// only as whole words, because the text also holds the account's name:
    /// "Design Institute" contains "sign in" and "Terror Films" "error".
    static func state(from text: String) -> SyncState {
        let status = statusPart(of: text)
        let t = (status ?? text).lowercased()

        if t.containsAny("not signed in", "sign in", "signed out", "sign-in", "log in", "login required",
                         "reauthent", "re-authent", "credentials", "authentication", "isn't set up")
        {
            return .needsSignIn
        }
        if t.containsAny("error", "can't sync", "cannot sync", "couldn't sync", "unable to sync", "sync failed",
                         "problem", "disconnected", "not connected", "isn't connected", "offline", "conflict", "account is full",
                         "storage is full", "out of space", "blocked")
        {
            return .error(nil)
        }
        if t.containsAny("paused", "synchronization is disabled", "not syncing") {
            return .paused
        }
        if t.containsAny("syncing", "sync is running", "sync running", "uploading", "downloading", "processing", "preparing", "indexing",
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
        guard let status, let line = status.split(separator: "\n").first else { return .unknown }
        let words = line.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ".…")))
        return words.isEmpty || words.count > 40 ? .unknown : .message(words)
    }

    /// The text without the app and account names around the status: the
    /// first line of OneDrive and Dropbox, and Nextcloud's "macOS VFS for
    /// <account>: ". Nil when the text has another form or holds only names.
    private static func statusPart(of text: String) -> String? {
        let lines = text.split(separator: "\n").map(String.init)
        guard let title = lines.first else { return nil }
        if title.hasPrefix("OneDrive — ") || title.hasPrefix("OneDrive - ") || title.contains(/^Dropbox( [\d.]+)?$/) {
            let rest = lines.filter { $0 != title }
            return rest.isEmpty ? nil : rest.joined(separator: "\n")
        }
        guard lines.contains(where: { $0.hasPrefix("macOS VFS for ") }) else { return nil }
        return lines.map { line in
            guard line.hasPrefix("macOS VFS for "), let colon = line.range(of: ": ", options: .backwards) else { return line }
            return String(line[colon.upperBound...])
        }.joined(separator: "\n")
    }

    /// Finds "42%", "3 of 10" or "1.5 MB of 2 GB" in a lower-case status string.
    static func fraction(in text: String) -> Double? {
        if let m = text.firstMatch(of: /(\d+(?:\.\d+)?)\s?%/), let pct = Double(m.1), pct <= 100 {
            return pct / 100
        }
        if let m = text.firstMatch(of: /(\d[\d,.]*)\s*([kmgt]?b)?\s+of\s+(\d[\d,.]*)\s*([kmgt]?b)?/),
           let a = Double(m.1.replacing(",", with: "")), let b = Double(m.3.replacing(",", with: ""))
        {
            // "512 of 900 KB" gives the unit once.
            let done = a * scale(m.2 ?? m.4), total = b * scale(m.4)
            if total > 0, done <= total { return done / total }
        }
        return nil
    }

    private static func scale(_ unit: Substring?) -> Double {
        switch unit?.first {
        case "k": 1e3
        case "m": 1e6
        case "g": 1e9
        case "t": 1e12
        default: 1
        }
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
