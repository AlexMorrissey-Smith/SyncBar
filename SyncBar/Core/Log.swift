import Foundation

/// Appends diagnostic lines to ~/Library/Logs/SyncBar.log and the unified log.
enum Log {
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Logs/SyncBar.log")

    private static let maxSize = 1_000_000

    /// Moves a full log to SyncBar.old.log, replacing the previous one.
    private static func trimIfNeeded() {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        guard size > maxSize else { return }
        let old = url.deletingLastPathComponent().appending(path: "SyncBar.old.log")
        try? FileManager.default.removeItem(at: old)
        try? FileManager.default.moveItem(at: url, to: old)
    }

    static func write(_ message: String) {
        NSLog("SyncBar: %@", message)
        let line = "\(Date().formatted(.iso8601)) \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        trimIfNeeded()
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }
}
