import DictationCore
import Testing

@Suite("Other apps' bars") struct ScreenBarsTests {
    /// The ultrawide under a laptop, as AppKit has it, with the menu bar hidden so its visible frame is the whole screen.
    let screen = BarRect(x: -2560, y: -1047, width: 2560, height: 1080)

    @Test func cameraHousingUsesGlobalCoordinatesAndRequiresBothSafeAreas() {
        let laptop = BarRect(x: -1512, y: -982, width: 1512, height: 982)
        let left = BarRect(x: -1512, y: -32, width: 663.5, height: 32)
        let right = BarRect(x: -663.5, y: -32, width: 663.5, height: 32)
        #expect(laptop.cameraHousing(topInset: 32, left: left, right: right) ==
                BarRect(x: -848.5, y: -32, width: 185, height: 32))
        #expect(laptop.cameraHousing(topInset: 0, left: left, right: right) == nil)
        #expect(laptop.cameraHousing(topInset: 32, left: left, right: nil) == nil)
        #expect(laptop.cameraHousing(topInset: 32, left: right, right: left) == nil)
        #expect(screen.cameraHousing(topInset: 0, left: nil, right: nil) == nil)
    }

    @Test func topRecordingWithoutNotchClearsOnlyItsOwnDisplaysCallback() {
        let call = BarRect(x: -1540, y: -155, width: 520, height: 180)
        let area = screen.belowCallback(call)
        let bar = BarEdge.top.place(width: 266, height: 64, in: area, inset: 0)
        #expect(bar.maxY == call.minY - 8)
        #expect(bar.midX == screen.midX)
        #expect(area.belowCallback(call) == area)
        #expect(screen.belowCallback(BarRect(x: 100, y: -155, width: 520, height: 180)) == screen)
    }

    @Test func notchClearsNarrowStripsAndTheWholeRingingPanel() {
        let notch = BarRect(x: 530, y: 918, width: 452, height: 64)
        let strip = BarRect(x: 556, y: 940, width: 400, height: 42)
        let call = BarRect(x: 496, y: 792, width: 520, height: 190)
        #expect(notch.recordingCeiling(strips: [strip], ringing: nil) == 940)
        #expect(notch.recordingCeiling(strips: [], ringing: call) == 792)
        #expect(notch.recordingCeiling(strips: [strip], ringing: call) == 792)
        let stop = BarRect(x: 965, y: 950, width: 40, height: 32)
        #expect(notch.recordingCeiling(strips: [stop], ringing: nil) == 950)
    }

    @Test func aTopStripPushesTheRingingPanelIntoTheFallbackArea() {
        let notch = BarRect(x: 530, y: 918, width: 452, height: 64)
        let strip = BarRect(x: 0, y: 918, width: 1512, height: 64)
        let call = BarRect(x: 496, y: 730, width: 520, height: 180)
        let area = BarRect(x: 0, y: 0, width: 1512, height: 918)
        #expect(notch.recordingCeiling(strips: [strip], ringing: call, fallbackArea: area) == 730)
        let elsewhere = BarRect(x: 1600, y: 730, width: 520, height: 180)
        #expect(notch.recordingCeiling(strips: [strip], ringing: elsewhere, fallbackArea: area) == 918)
    }

    @Test func unrelatedWindowsLeaveTheNotchAvailable() {
        let notch = BarRect(x: 530, y: 918, width: 452, height: 64)
        let otherDisplay = BarRect(x: 496, y: 982, width: 520, height: 190)
        let left = BarRect(x: 10, y: 950, width: 400, height: 32)
        let overlay = BarRect(x: 0, y: 0, width: 1512, height: 982)
        #expect(notch.recordingCeiling(strips: [left, overlay], ringing: otherDisplay) == nil)
        #expect(notch.recordingCeiling(strips: [], ringing: nil) == nil)
    }

    @Test func aTilersTopBarIsLeftOut() {
        let omniBar = BarRect(x: -2560, y: 1, width: 2560, height: 32)
        #expect(screen.clear(of: [omniBar]) == BarRect(x: -2560, y: -1047, width: 2560, height: 1048))
    }

    @Test func barsOnEveryEdgeAreLeftOut() {
        let bars = [BarRect(x: -2560, y: -1047, width: 2000, height: 40),
                    BarRect(x: -2560, y: -1047, width: 30, height: 1080),
                    BarRect(x: -50, y: -900, width: 50, height: 800)]
        #expect(screen.clear(of: bars) == BarRect(x: -2530, y: -1007, width: 2480, height: 1040))
    }

    @Test func floatingWindowsOverlaysAndOtherScreensAreIgnored() {
        let others = [BarRect(x: -1500, y: 1, width: 400, height: 32),   // short, a menu bar extra's popover
                      BarRect(x: -2560, y: -1047, width: 2560, height: 1080), // full-screen overlay
                      BarRect(x: -2560, y: -500, width: 2560, height: 30),  // across the middle, not at an edge
                      BarRect(x: 0, y: 950, width: 1512, height: 32)]       // the laptop's own bar, another screen
        #expect(screen.clear(of: others) == screen)
    }
}
