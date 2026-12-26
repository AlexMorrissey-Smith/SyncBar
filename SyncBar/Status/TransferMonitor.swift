import Foundation

/// Live upload and download progress of File Provider accounts.
///
/// macOS publishes an `NSProgress` for each account's folder in
/// ~/Library/CloudStorage while files transfer (Finder's sidebar shows the
/// same one). Subscribing costs nothing and is always current, unlike a
/// `fileproviderctl dump`, which can hang while an account syncs.
/// OneDrive publishes none; its menu bar text carries a percentage instead.
@MainActor
final class TransferMonitor {
    private var subscribers: [URL: Any] = [:]
    private var published: [URL: [ObjectIdentifier: Progress]] = [:]

    /// Subscribes to new folders and drops the ones no longer listed.
    func watch(_ folders: Set<URL>) {
        for (folder, subscriber) in subscribers where !folders.contains(folder) {
            Progress.removeSubscriber(subscriber)
            subscribers[folder] = nil
            published[folder] = nil
        }
        for folder in folders where subscribers[folder] == nil {
            subscribers[folder] = Self.subscribe(to: folder, monitor: self)
        }
    }

    /// Bytes of all unfinished transfers in a folder, or nil when idle.
    func transfer(in folder: URL) -> TransferProgress? {
        TransferProgress.combined((published[folder] ?? [:]).values.map {
            TransferProgress(completedBytes: $0.completedUnitCount, totalBytes: $0.totalUnitCount)
        })
    }

    /// Not isolated, because Foundation does not promise to call the handlers
    /// on the main thread.
    private nonisolated static func subscribe(to folder: URL, monitor: TransferMonitor) -> Any {
        Progress.addSubscriber(forFileURL: folder) { [weak monitor] progress in
            Task { @MainActor in monitor?.published[folder, default: [:]][ObjectIdentifier(progress)] = progress }
            return {
                Task { @MainActor in monitor?.published[folder]?[ObjectIdentifier(progress)] = nil }
            }
        }
    }
}
