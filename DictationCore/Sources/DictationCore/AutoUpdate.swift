import Foundation

/// A release the app has already downloaded, unpacked beside itself and checked, and is holding until it can install it
/// without getting in the person's way. It is saved so a relaunch does not download it again.
public struct StagedUpdate: Codable, Equatable, Sendable {
    public static let folderPrefix = ".lip-service-update."
    public static let appName = "Lip Service.app"

    public var version: String
    /// The new app, inside a folder named `folderPrefix` plus an id, in the same folder as the installed app.
    public var app: String

    public init(version: String, app: String) { (self.version, self.app) = (version, app) }

    /// Whether this is the place an update stages itself for the installed app. The install job deletes the folder around
    /// the new app, so a saved record that points anywhere else is never used.
    public func isStaged(for installed: URL) -> Bool {
        let new = URL(fileURLWithPath: app)
        let folder = new.deletingLastPathComponent()
        return new.lastPathComponent == Self.appName && folder.lastPathComponent.hasPrefix(Self.folderPrefix)
            && folder.lastPathComponent.count > Self.folderPrefix.count
            && folder.deletingLastPathComponent().standardizedFileURL.path == installed.deletingLastPathComponent().standardizedFileURL.path
    }

    /// Whether it would still be an upgrade for the running app, so a copy left from an update that already installed
    /// is dropped, not installed again.
    public func isNewer(than running: Version) -> Bool { Version(version).map { $0 > running } ?? false }
}

/// What the app does with a release the update check has found, once the person has not turned automatic updates off.
public enum AutoUpdate {
    /// Whether to download and check this release now. Never for a release already held, one that is not newer, or
    /// one with no zip. `canInstall` is whether this copy can replace itself at all.
    public static func shouldStage(checkForUpdates: Bool, installUpdates: Bool, canInstall: Bool, release: Release,
                                   running: Version, staged: StagedUpdate?) -> Bool {
        guard checkForUpdates, installUpdates, canInstall, release.archive != nil, release.version > running else { return false }
        return staged?.version != release.version.description
    }

    /// Whether a held update may be installed at a quit. The person turning the setting off, or the check off, holds it
    /// back.
    public static func installsAtQuit(checkForUpdates: Bool, installUpdates: Bool, staged: StagedUpdate?, running: Version) -> Bool {
        guard checkForUpdates, installUpdates, let staged else { return false }
        return staged.isNewer(than: running)
    }
}

/// Decides when the app is quiet enough to restart itself for an update. The app tells it, now and then, whether the
/// person is using it, and it says yes only after a stretch with no use at all, so a restart never lands in the middle
/// of a dictation, a talk, a draft or a window the person has open.
public struct IdleGate: Sendable {
    /// How long nothing may have been in use before the app restarts by itself.
    public static let quietSeconds: TimeInterval = 180
    /// The same for a restart the person clicked. Long enough for the words of a dictation that just ended to be pasted
    /// and the clipboard put back, which takes a little over a second.
    public static let clickedQuietSeconds: TimeInterval = 2

    private var lastBusy: Date

    /// Starts as busy, so a restart is never made in the first minutes after the app opens.
    public init(now: Date = Date()) { lastBusy = now }

    public mutating func observe(busy: Bool, now: Date = Date()) {
        if busy { lastBusy = now }
    }

    public func isIdle(for seconds: TimeInterval = IdleGate.quietSeconds, now: Date = Date()) -> Bool {
        now.timeIntervalSince(lastBusy) >= seconds
    }
}
