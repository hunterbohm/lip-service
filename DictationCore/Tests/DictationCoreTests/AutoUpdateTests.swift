import Foundation
import Testing
@testable import DictationCore

private func version(_ text: String) -> Version { Version(text)! }
private let archive = "https://github.com/hunterbohm/lip-service/releases/download/v1.0.40/Lip-Service-1.0.40.zip"
private func release(_ tag: String = "v1.0.40", zip: Bool = true) -> Release {
    Release(tag: tag, page: "https://github.com/hunterbohm/lip-service/releases/tag/\(tag)",
            archive: zip ? "https://github.com/hunterbohm/lip-service/releases/download/\(tag)/Lip-Service-\(tag.dropFirst()).zip" : nil)!
}

@Suite("Install updates setting") struct InstallUpdatesSettingTests {
    @Test func isOnByDefaultAndForSettingsSavedBeforeItExisted() throws {
        #expect(Settings().installUpdates)
        let old = try JSONDecoder().decode(Settings.self, from: Data("{\"checkForUpdates\":true}".utf8))
        #expect(old.installUpdates)
    }

    @Test func staysOffOnceTurnedOffAndLeavesTheOtherSettingsAlone() throws {
        var off = Settings()
        off.installUpdates = false
        let back = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(off))
        #expect(!back.installUpdates)
        #expect(back.checkForUpdates)
        #expect(back.sendUsageCount)
    }
}

@Suite("Automatic update policy") struct AutoUpdatePolicyTests {
    private func stage(check: Bool = true, install: Bool = true, canInstall: Bool = true, release: Release = release(),
                       running: String = "1.0.34", staged: StagedUpdate? = nil) -> Bool {
        AutoUpdate.shouldStage(checkForUpdates: check, installUpdates: install, canInstall: canInstall, release: release,
                               running: version(running), staged: staged)
    }

    @Test func downloadsANewerSignedReleaseWhenEverythingIsOn() {
        #expect(stage())
    }

    @Test func doesNothingWhenThePersonTurnedItOffOrTheCheckOff() {
        #expect(!stage(install: false))
        #expect(!stage(check: false))
    }

    @Test func doesNothingForACopyThatCannotReplaceItselfOrAReleaseWithNoZip() {
        #expect(!stage(canInstall: false))
        #expect(!stage(release: release(zip: false)))
    }

    @Test func doesNothingForAReleaseThatIsNotNewer() {
        #expect(!stage(running: "1.0.40"))
        #expect(!stage(running: "1.0.41"))
    }

    @Test func doesNotDownloadWhatItAlreadyHolds() {
        #expect(!stage(staged: StagedUpdate(version: "1.0.40", app: "/Applications/.lip-service-update.A/Lip Service.app")))
        #expect(stage(staged: StagedUpdate(version: "1.0.39", app: "/Applications/.lip-service-update.A/Lip Service.app")))
    }

    @Test func installsAtAQuitOnlyWithBothSettingsOnAndANewerHeldUpdate() {
        let held = StagedUpdate(version: "1.0.40", app: "/Applications/.lip-service-update.A/Lip Service.app")
        #expect(AutoUpdate.installsAtQuit(checkForUpdates: true, installUpdates: true, staged: held, running: version("1.0.34")))
        #expect(!AutoUpdate.installsAtQuit(checkForUpdates: true, installUpdates: false, staged: held, running: version("1.0.34")))
        #expect(!AutoUpdate.installsAtQuit(checkForUpdates: false, installUpdates: true, staged: held, running: version("1.0.34")))
        #expect(!AutoUpdate.installsAtQuit(checkForUpdates: true, installUpdates: true, staged: nil, running: version("1.0.34")))
        #expect(!AutoUpdate.installsAtQuit(checkForUpdates: true, installUpdates: true, staged: held, running: version("1.0.40")))
    }
}

@Suite("Held update") struct StagedUpdateTests {
    private let installed = URL(fileURLWithPath: "/Applications/Lip Service.app")

    @Test func isOnlyTheAppInsideAStagingFolderBesideTheInstalledApp() {
        #expect(StagedUpdate(version: "1.0.40", app: "/Applications/.lip-service-update.ABC/Lip Service.app").isStaged(for: installed))
        // The install job deletes the folder around the new app, so a record that points anywhere else must be refused.
        for app in ["/Applications/Lip Service.app", "/Applications/Other/Lip Service.app", "/Users/someone/Documents/Lip Service.app",
                    "/Applications/.lip-service-update./Lip Service.app", "/Applications/.lip-service-update.ABC/Other.app",
                    "/Applications/.lip-service-update.ABC/x/Lip Service.app", "/.lip-service-update.ABC/Lip Service.app",
                    "/Applications/.lip-service-update.ABC/../Lip Service.app"] {
            #expect(!StagedUpdate(version: "1.0.40", app: app).isStaged(for: installed), "\(app)")
        }
    }

    @Test func isNewerOnlyThanAnOlderRunningApp() {
        let held = StagedUpdate(version: "1.0.40", app: "x")
        #expect(held.isNewer(than: version("1.0.39")))
        #expect(!held.isNewer(than: version("1.0.40")))
        #expect(!held.isNewer(than: version("1.0.41")))
        #expect(!StagedUpdate(version: "garbage", app: "x").isNewer(than: version("1.0.1")))
    }

    @Test func survivesBeingSavedAndRead() throws {
        let held = StagedUpdate(version: "1.0.40", app: "/Applications/.lip-service-update.A/Lip Service.app")
        #expect(try JSONDecoder().decode(StagedUpdate.self, from: JSONEncoder().encode(held)) == held)
    }
}

@Suite("Idle gate") struct IdleGateTests {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    @Test func isNotIdleRightAfterTheAppOpens() {
        #expect(!IdleGate(now: start).isIdle(now: start.addingTimeInterval(IdleGate.quietSeconds - 1)))
    }

    @Test func isIdleAfterAFullQuietStretch() {
        #expect(IdleGate(now: start).isIdle(now: start.addingTimeInterval(IdleGate.quietSeconds)))
    }

    @Test func useRestartsTheWait() {
        var gate = IdleGate(now: start)
        gate.observe(busy: true, now: start.addingTimeInterval(500))
        #expect(!gate.isIdle(now: start.addingTimeInterval(500 + IdleGate.quietSeconds - 1)))
        #expect(gate.isIdle(now: start.addingTimeInterval(500 + IdleGate.quietSeconds)))
    }

    @Test func aClickedRestartWaitsOnlyUntilTheLastWordsArePasted() {
        let quiet = IdleGate.clickedQuietSeconds
        var gate = IdleGate(now: start)
        gate.observe(busy: true, now: start.addingTimeInterval(500))
        #expect(!gate.isIdle(for: quiet, now: start.addingTimeInterval(500 + quiet - 0.1)))
        #expect(gate.isIdle(for: quiet, now: start.addingTimeInterval(500 + quiet)))
        #expect(!gate.isIdle(now: start.addingTimeInterval(500 + quiet)))
    }

    @Test func aQuietObservationDoesNotRestartTheWait() {
        var gate = IdleGate(now: start)
        gate.observe(busy: false, now: start.addingTimeInterval(100))
        #expect(gate.isIdle(now: start.addingTimeInterval(IdleGate.quietSeconds)))
    }
}
