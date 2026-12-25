import AppKit
import DictationCore
import Foundation
import Security
import os

/// Installs a newer release from inside the app. It downloads the release's zip, unpacks it beside the installed app,
/// and holds it only if the app inside is this app at the offered version, signed by the same Apple team with a
/// Developer ID certificate, and accepted by Gatekeeper, which means Apple notarized it. Installing it hands it to a
/// one-shot launchd job that waits for the app to quit, checks it again, swaps the bundle and, for a restart, opens the
/// new one. That happens when the person clicks Update, when the app has been idle for a while, or when the app next
/// quits, unless they turned automatic updates off, in which case only the click installs.
///
/// A build with no Developer ID signature of its own, such as one built from source, has no team to match, so it
/// offers the release page as before.
enum UpdateInstall {
    static let jobLabel = "com.hunterbohm.dictation.update"
    private static let log = Logger(subsystem: "com.hunterbohm.dictation", category: "update")
    private static let sizeLimit: Int64 = 400 << 20
    private static let stagingPrefix = StagedUpdate.folderPrefix

    /// The requirement every update must meet, from the running app's own Developer ID signature. Nil when the running app
    /// has none, or when its signature does not satisfy the requirement it would hold updates to.
    static func requirement() -> String? {
        guard let bundleID = Bundle.main.bundleIdentifier, let code = selfStaticCode() else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              let text = SignedUpdate.requirement(teamID: team, bundleID: bundleID) else { return nil }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess else { return nil }
        return text
    }

    private static func selfStaticCode() -> SecStaticCode? {
        var running: SecCode?
        var code: SecStaticCode?
        guard SecCodeCopySelf([], &running) == errSecSuccess, let running, SecCodeCopyStaticCode(running, [], &code) == errSecSuccess else { return nil }
        return code
    }

    /// Whether this copy can update itself in place: it holds a Developer ID signature and sits where it can be replaced.
    static func isAvailable() -> Bool {
        guard requirement() != nil else { return false }
        let app = Bundle.main.bundleURL
        return SignedUpdate.canReplace(at: app, parentWritable: FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path))
    }

    private static var folder: URL { SupportFolder.url.appending(path: "update", directoryHint: .isDirectory) }
    private static var stagedFile: URL { folder.appending(path: "staged.json") }
    /// Set once the install job owns the update, so the quit that follows does not hand over a second one.
    @MainActor private static var handedOver = false

    /// Downloads the release, checks it, and starts the install job once `whenFree` returns, then asks the app to quit and
    /// open again. An update already downloaded and checked in the background installs without downloading again. Throws a
    /// message for the person.
    @MainActor static func install(_ release: Release, running: Version, whenFree: @MainActor () async -> Void) async throws {
        let staged: StagedUpdate
        if let held = held(for: release) { staged = held } else { staged = try await prepare(release, running: running) }
        // Last, since the download takes long enough to begin a dictation.
        await whenFree()
        try apply(staged, reopen: true)
        NSApp.terminate(nil)
    }

    /// The update held for this release, when it is still there and still passes the cheap checks.
    @MainActor static func held(for release: Release) -> StagedUpdate? {
        guard let staged = loadStaged(), staged.version == release.version.description else { return nil }
        return staged
    }

    /// Downloads the release, unpacks it beside the installed app, and checks it: this app, the offered version, newer
    /// than the running one, signed by this app's own team, and notarized. Installs nothing and does not quit. The result
    /// is saved so the next launch can find it.
    @MainActor static func prepare(_ release: Release, running: Version) async throws -> StagedUpdate {
        guard let archive = release.archive, let requirement = requirement() else { throw DictationError("This copy can't update itself. Use Release page.") }
        let app = Bundle.main.bundleURL
        guard let bundleID = Bundle.main.bundleIdentifier,
              SignedUpdate.canReplace(at: app, parentWritable: FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path)) else {
            throw DictationError("Lip Service can't replace itself where it is. Move it to Applications and open it from there.")
        }
        let parent = app.deletingLastPathComponent()
        discard()
        removeStaleStaging(in: parent)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let staging = parent.appending(path: stagingPrefix + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var kept = false
        defer {
            try? FileManager.default.removeItem(at: folder.appending(path: "download.zip"))
            if !kept { try? FileManager.default.removeItem(at: staging) }
        }
        do {
            let zip = folder.appending(path: "download.zip")
            try await download(archive, to: zip)
            let unpacked = staging.appending(path: "unpacked", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: unpacked, withIntermediateDirectories: false)
            let unzip = try await run(SignedUpdate.unzip(zip, into: unpacked))
            guard unzip.status == 0 else { throw SignedUpdate.Refusal.notAnApp(unzip.text) }
            let items = try FileManager.default.contentsOfDirectory(atPath: unpacked.path).filter { !$0.hasPrefix(".") && $0 != "__MACOSX" }
            guard items.count == 1, let name = items.first, name.hasSuffix(".app") else {
                throw SignedUpdate.Refusal.notAnApp("expected one app, found \(items.sorted())")
            }
            // Hold the app at a fixed name inside a folder only this install uses, so nothing else can swap it between the checks and the install.
            let candidate = staging.appending(path: StagedUpdate.appName)
            try FileManager.default.moveItem(at: unpacked.appending(path: name), to: candidate)
            try? FileManager.default.removeItem(at: unpacked)
            let info = (FileManager.default.contents(atPath: candidate.appending(path: "Contents/Info.plist").path))
                .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
            try SignedUpdate.vet(info: info, bundleID: bundleID, offered: release.version, running: running)
            let signature = try await run(SignedUpdate.verifySignature(candidate, requirement: requirement))
            guard signature.status == 0 else { throw SignedUpdate.Refusal.signature(signature.text) }
            let gatekeeper = try await run(SignedUpdate.assess(candidate))
            guard gatekeeper.status == 0 else { throw SignedUpdate.Refusal.gatekeeper(gatekeeper.text) }
            let staged = StagedUpdate(version: release.version.description, app: candidate.path)
            try JSONEncoder().encode(staged).write(to: stagedFile, options: .atomic)
            kept = true
            return staged
        } catch let refusal as SignedUpdate.Refusal {
            log.error("update refused: \(refusal.description, privacy: .public)")
            throw DictationError(refusal.description)
        }
    }

    /// The update held from an earlier run or this one, if its record is genuine, its app is still there, and it is newer
    /// than this app. Anything else is cleaned up.
    @MainActor static func loadStaged() -> StagedUpdate? {
        guard let data = FileManager.default.contents(atPath: stagedFile.path), let staged = try? JSONDecoder().decode(StagedUpdate.self, from: data) else { return nil }
        guard let running = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).flatMap(Version.init),
              staged.isStaged(for: Bundle.main.bundleURL), staged.isNewer(than: running),
              FileManager.default.fileExists(atPath: staged.app) else {
            discard(removing: staged)
            return nil
        }
        return staged
    }

    /// Removes the held update and its record.
    @MainActor static func discard(removing staged: StagedUpdate? = nil) {
        let held = staged ?? FileManager.default.contents(atPath: stagedFile.path).flatMap { try? JSONDecoder().decode(StagedUpdate.self, from: $0) }
        if let held, held.isStaged(for: Bundle.main.bundleURL) {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: held.app).deletingLastPathComponent())
        }
        try? FileManager.default.removeItem(at: stagedFile)
    }

    /// Starts the one-shot job that swaps the held update in once this app has quit. With `reopen` it opens the new copy
    /// after, which is a restart for the update; without, the app stays quit, which is a quit the person chose. The job
    /// checks the update's signature and Gatekeeper's verdict again before it swaps.
    @MainActor static func apply(_ staged: StagedUpdate, reopen: Bool, quietly: Bool = false) throws {
        let app = Bundle.main.bundleURL
        guard !handedOver, let requirement = requirement(), staged.isStaged(for: app), FileManager.default.fileExists(atPath: staged.app) else {
            throw DictationError("This copy can't update itself. Use Release page.")
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let plist = folder.appending(path: "install.plist")
        let job = SignedUpdate.job(label: jobLabel, pid: ProcessInfo.processInfo.processIdentifier, new: URL(fileURLWithPath: staged.app), destination: app,
                                   log: folder.appending(path: "install.log"), reopen: reopen, requirement: requirement,
                                   note: quietly ? LaunchAgent.handOverNote : nil)
        try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0).write(to: plist, options: .atomic)
        let domain = "gui/\(getuid())"
        // A job left from an earlier try would make this one fail to load.
        _ = launchctl(["bootout", "\(domain)/\(jobLabel)"])
        let started = launchctl(["bootstrap", domain, plist.path])
        guard started.status == 0 else { throw DictationError("macOS would not start the installer: " + started.text) }
        handedOver = true
    }

    /// Hands a held update to the install job as the app quits, so it is in place the next time the app opens. The app
    /// stays quit. Does nothing when there is none, or the install job has it already.
    @MainActor static func applyAtQuit(_ staged: StagedUpdate) {
        guard !handedOver else { return }
        do { try apply(staged, reopen: false) } catch { log.error("update at quit failed: \(error.localizedDescription, privacy: .public)") }
    }

    /// A logout, restart or shutdown ends the install job with the session, so the update goes in by one exchange of the
    /// two apps, made here as the app ends. The new app is checked against the signing requirement and Gatekeeper first. The old app is
    /// left in the staging folder, and the next launch removes it. Does nothing when the volume cannot exchange, and the
    /// update waits for the next quit or idle stretch.
    @MainActor static func exchangeAtShutdown(_ staged: StagedUpdate) {
        let app = Bundle.main.bundleURL
        guard !handedOver, let text = requirement(), staged.isStaged(for: app), FileManager.default.fileExists(atPath: staged.app) else { return }
        var requirement: SecRequirement?
        var code: SecStaticCode?
        let new = URL(fileURLWithPath: staged.app)
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(new as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures), requirement) == errSecSuccess else {
            log.error("update at shutdown refused: the held copy does not pass its signature check")
            return
        }
        // The same Gatekeeper verdict the install job asks for, so a release whose notarization was revoked is not installed.
        let assess = SignedUpdate.assess(new)
        guard run(assess.executable, assess.arguments, timeout: min(assess.timeout, 10)) == 0 else {
            log.error("update at shutdown refused: Gatekeeper would not accept the held copy")
            return
        }
        if SignedUpdate.exchange(new, withInstalled: app) { handedOver = true } else { log.error("update at shutdown: this volume could not exchange the apps") }
    }

    /// Removes staging folders beside the app that are not the held update: the old app an exchange left behind, and what a
    /// killed download left. Run at launch.
    @MainActor static func removeLeftovers(keeping staged: StagedUpdate?) {
        let parent = Bundle.main.bundleURL.deletingLastPathComponent()
        let keep = staged.map { URL(fileURLWithPath: $0.app).deletingLastPathComponent().lastPathComponent }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        for name in names where name.hasPrefix(stagingPrefix) && name != keep { try? FileManager.default.removeItem(at: parent.appending(path: name)) }
    }

    /// Runs a tool to its end, or stops it after `timeout` seconds. Its exit status, or -1 when it could not run or timed out.
    private static func run(_ executable: String, _ arguments: [String], timeout: Double) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return -1 }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            return -1
        }
        return process.terminationStatus
    }

    private static func launchctl(_ arguments: [String]) -> (status: Int32, text: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return (-1, error.localizedDescription) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// An earlier attempt that was killed leaves its folder beside the app.
    private static func removeStaleStaging(in parent: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        for name in names where name.hasPrefix(stagingPrefix) { try? FileManager.default.removeItem(at: parent.appending(path: name)) }
    }

    private static func download(_ url: URL, to file: URL) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 30 * 60
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        var request = URLRequest(url: url)
        request.setValue("Lip Service", forHTTPHeaderField: "User-Agent")
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (temporary, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw DictationError("GitHub answered \(status) for the download.") }
        let size = (try? temporary.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init) ?? 0
        guard size > 0, size <= sizeLimit else { throw DictationError("The download is \(size) bytes, which is not a Lip Service release.") }
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: temporary, to: file)
    }

    private struct Ran { var status: Int32; var text: String }

    private static func run(_ command: SignedUpdate.Command) async throws -> Ran {
        let done = try await Process.runToEnd(command.executable, command.arguments, input: Data(), timeout: command.timeout)
        let text = String(decoding: done.output.prefix(2000), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if done.timedOut { return Ran(status: -1, text: "timed out") }
        return Ran(status: done.status, text: text.isEmpty ? "exit \(done.status)" : text)
    }
}
