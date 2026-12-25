import AppKit
import DictationCore
import Foundation
import Observation

extension DefaultsStore: UpdateCheckStore {}

enum UpdateCheck {
    static let url = URL(string: "https://api.github.com/repos/hunterbohm/lip-service/releases/latest")!

    /// Off whenever `LS_DEFAULTS` points the app at a test's settings, so no test or bench run asks GitHub or marks a day.
    @MainActor static func checker(preferences: Preferences) -> UpdateChecker {
        UpdateChecker(
            store: DefaultsStore(.standard),
            isEnabled: { SettingsStore.isReal && preferences.current.settings.checkForUpdates },
            running: (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).flatMap(Version.init),
            fetch: get)
    }

    /// A GET with no cookies and no cache that sends only what GitHub requires: a fixed User-Agent, not the system's,
    /// which names the app's build and the macOS kernel. Any failure is dropped.
    static func get() async -> Data? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 15
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.waitsForConnectivity = false
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Lip Service", forHTTPHeaderField: "User-Agent")
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200 else {
            return nil
        }
        return data
    }
}

/// The newest release the checker has found that is newer than this app, for the menu and the Home page to show. With
/// automatic updates on, which they are unless the person turned them off, it also downloads and checks that release in
/// the background, and installs it when the app has been idle for a while or the next time the app quits. It never
/// interrupts a dictation, a talk or an open window, and it never quits the app while one is in use.
@MainActor @Observable final class UpdateNotice {
    @ObservationIgnored private let checker: UpdateChecker
    @ObservationIgnored private let settings: @MainActor () -> Settings
    @ObservationIgnored private var gate = IdleGate()
    /// Whether a restart would cut something short now, for a click. Unlike `gate` it leaves out the app's own window, since
    /// that is where Update is clicked.
    @ObservationIgnored var isInUse: @MainActor () -> Bool = { false }
    /// The version a background download failed for, so it is not tried again until the next launch.
    @ObservationIgnored private var failedBackground: Version?
    @ObservationIgnored private var systemEnding = false
    private var checks = 0

    init(_ checker: UpdateChecker, settings: @escaping @MainActor () -> Settings) {
        (self.checker, self.settings) = (checker, settings)
        staged = SettingsStore.isReal ? UpdateInstall.loadStaged() : nil
        if SettingsStore.isReal { UpdateInstall.removeLeftovers(keeping: staged) }
    }

    /// Reads `checks` so a finished check redraws what shows it.
    var available: Release? {
        _ = checks
        return checker.available
    }

    func check() async {
        await checker.checkIfDue()
        checks += 1
        await stageIfWanted()
    }

    /// What the update is doing. A failure keeps its message on screen until the next try.
    enum Phase: Equatable { case idle, preparing, installing, failed(String) }

    private(set) var phase = Phase.idle

    /// The newer release this app has already downloaded and checked, waiting for a quiet moment or the next quit.
    var staged: StagedUpdate?

    /// The held update, when it is the release on offer.
    var ready: Release? {
        guard let release = available, staged?.version == release.version.description else { return nil }
        return release
    }

    /// Whether this copy can install an update itself: it is signed by a Developer ID team and sits where it can be
    /// replaced, and the release has a zip. Otherwise the person downloads it from the release page.
    func canInstall(_ release: Release) -> Bool { release.archive != nil && UpdateInstall.isAvailable() }

    func download(_ release: Release) { NSWorkspace.shared.open(release.page) }

    /// Downloads the release, checks that it is signed by this app's own team and notarized, replaces this app, and
    /// opens the new one. The app quits when the install starts, which waits for a dictation, a talk or a draft to end. An
    /// update held already installs without downloading.
    func install(_ release: Release) {
        guard phase != .installing, phase != .preparing, let running = Self.running else { return }
        phase = .installing
        Task {
            do {
                try await UpdateInstall.install(release, running: running, whenFree: waitWhileInUse)
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    /// Returns after a short stretch with nothing in use. The stretch is watched even when nothing is in use at the click,
    /// since the last words may still be on their way into a field.
    private func waitWhileInUse() async {
        var quiet = IdleGate()
        while !quiet.isIdle(for: IdleGate.clickedQuietSeconds) {
            try? await Task.sleep(for: .milliseconds(200))
            quiet.observe(busy: isInUse())
        }
    }

    /// Downloads and checks the newest release in the background, when automatic updates are on and this copy can
    /// replace itself. A failure is logged and not shown: the person did not ask, and the Update button still works.
    func stageIfWanted() async {
        let current = settings()
        guard SettingsStore.isReal, phase == .idle, let release = available, let running = Self.running, failedBackground != release.version,
              AutoUpdate.shouldStage(checkForUpdates: current.checkForUpdates, installUpdates: current.installUpdates, canInstall: canInstall(release),
                                     release: release, running: running, staged: staged) else { return }
        phase = .preparing
        defer { if phase == .preparing { phase = .idle } }
        do {
            let prepared = try await UpdateInstall.prepare(release, running: running)
            // The person may have turned automatic installs off while it downloaded.
            let now = settings()
            if now.checkForUpdates, now.installUpdates { staged = prepared } else { UpdateInstall.discard(removing: prepared) }
        } catch {
            failedBackground = release.version
            staged = UpdateInstall.loadStaged()
        }
    }

    /// Notes that the person is using the app, so the idle restart waits for a long stretch after.
    func observe(busy: Bool) { gate.observe(busy: busy) }

    /// Called every half minute with whether the person is using the app. Installs the held update, and restarts the
    /// app, only after a long stretch of no use at all.
    func tick(busy: Bool) {
        observe(busy: busy)
        let current = settings()
        guard SettingsStore.isReal, gate.isIdle(), phase == .idle, let running = Self.running,
              AutoUpdate.installsAtQuit(checkForUpdates: current.checkForUpdates, installUpdates: current.installUpdates, staged: staged, running: running),
              let staged else { return }
        phase = .installing
        do {
            try UpdateInstall.apply(staged, reopen: true, quietly: true)
            NSApp.terminate(nil)
        } catch {
            phase = .idle
            failedBackground = Version(staged.version)
            self.staged = nil
            UpdateInstall.discard(removing: staged)
        }
    }

    /// A logout, restart or shutdown has begun. macOS ends the install job with the session, so a quit from here on
    /// installs by exchanging the two apps in one step instead.
    func systemIsEnding() { systemEnding = true }

    /// The app is quitting. A held update goes to the install job now, which swaps it in once the app has gone and leaves
    /// the app quit.
    func applyAtQuit() {
        let current = settings()
        guard SettingsStore.isReal, let staged, let running = Self.running,
              AutoUpdate.installsAtQuit(checkForUpdates: current.checkForUpdates, installUpdates: current.installUpdates, staged: staged, running: running)
        else { return }
        if systemEnding { UpdateInstall.exchangeAtShutdown(staged) } else { UpdateInstall.applyAtQuit(staged) }
    }

    /// Automatic updates were turned off: the held update is deleted, and only the Update button installs one. One that a
    /// click is waiting to install stays.
    func discardStaged() {
        guard phase != .installing else { return }
        UpdateInstall.discard(removing: staged)
        staged = nil
        failedBackground = nil
    }

    private static var running: Version? { (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).flatMap(Version.init) }
}
