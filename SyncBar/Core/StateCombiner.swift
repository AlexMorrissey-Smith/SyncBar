import Foundation

/// Combines the menu bar item's text, live transfer progress and the last
/// `fileproviderctl dump` into one state per account.
enum StateCombiner {
    /// A dump older than this is ignored.
    static let snapshotLifetime: TimeInterval = 5 * 60

    static func state(
        isRunning: Bool,
        menuBarText: String?,
        transfer: TransferProgress? = nil,
        snapshot: FileProviderSnapshot?,
        snapshotDate: Date?,
        now: Date = Date()
    ) -> SyncState {
        guard isRunning else { return .appNotRunning }

        var fast = menuBarText.map(StatusTextParser.state(from:)) ?? .unknown
        switch fast {
        case .syncing(let textFraction):
            // Byte counts are finer than the app's own percentage.
            fast = .syncing(fraction: transfer?.fraction ?? textFraction)
        case .unknown, .message:
            if let transfer { fast = .syncing(fraction: transfer.fraction) }
        default:
            break
        }

        guard let snapshot, let snapshotDate, now.timeIntervalSince(snapshotDate) < snapshotLifetime else {
            return fast
        }

        // The File Provider framework knows about a lost sign-in even when the
        // app's tooltip has not caught up.
        if !snapshot.isRegistered || snapshot.needsAuth == true { return .needsSignIn }

        switch fast {
        case .unknown:
            // Only fall back to the dump's own verdict (including its error
            // count, which also counts Spotlight indexing errors) when the app
            // itself tells us nothing.
            return snapshot.impliedState
        default:
            return fast
        }
    }
}
