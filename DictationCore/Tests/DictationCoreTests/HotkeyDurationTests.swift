import Testing
@testable import DictationCore

private func t(_ s: Double) -> Instant { Instant(seconds: s) }

private let hour = 3_600.0
private let longSpans = [601.0, hour, 8 * hour]

/// Drives the machine the way KeyTap does: each input is handled, then every deadline the machine asks for is
/// delivered as a tick until it asks for none or the next one lies past `until`. Time is virtual, so nothing waits.
/// Returns the commands and how many ticks were delivered, which a timer that re-arms itself would run up.
private struct Shell {
    var machine = HotkeyMachine.idle
    let timing = HotkeyTiming()
    var commands: [CaptureCommand] = []
    var ticks = 0

    mutating func feed(_ input: KeyInput) {
        commands += machine.handle(input, timing: timing).commands
    }

    /// Lets the timer run from the last event up to `until`.
    mutating func idle(until end: Instant) {
        while let deadline = machine.deadline(timing), deadline <= end {
            ticks += 1
            #expect(ticks < 10, "a timer re-armed itself")
            if ticks >= 10 { return }
            feed(.tick(deadline))
        }
    }

    mutating func run(_ inputs: [KeyInput]) {
        for input in inputs {
            idle(until: input.time)
            feed(input)
        }
    }
}

private extension KeyInput {
    var time: Instant {
        switch self {
        case .hotkeyDown(let t), .hotkeyUp(let t), .otherKey(let t, _), .stopClicked(let t), .cancelClicked(let t), .tick(let t): t
        }
    }
}

private let doubleTap: [KeyInput] = [.hotkeyDown(t(0)), .hotkeyUp(t(0.1)), .hotkeyDown(t(0.3)), .hotkeyUp(t(0.4))]

@Suite("Hotkey capture length") struct HotkeyDurationTests {
    @Test(arguments: longSpans) func aLongHoldRecordsUntilTheRelease(span: Double) {
        var shell = Shell()
        shell.run([.hotkeyDown(t(0))])
        shell.idle(until: t(span))
        #expect(shell.machine == .pressed(since: t(0), shown: true))
        #expect(shell.machine.isCapturing)
        #expect(shell.machine.deadline(shell.timing) == nil)
        #expect(shell.commands == [.start])
        shell.run([.hotkeyUp(t(span))])
        #expect(shell.machine == .idle)
        #expect(shell.commands == [.start, .finish])
        #expect(shell.ticks == 1)  // the bar delay only
    }

    @Test(arguments: longSpans) func aLongHoldStillCancelsOnAnotherKey(span: Double) {
        var shell = Shell()
        shell.run([.hotkeyDown(t(0)), .otherKey(t(span), isEscape: false), .hotkeyUp(t(span + 1))])
        #expect(shell.machine == .idle)
        #expect(shell.commands == [.start, .cancel])
    }

    @Test(arguments: longSpans) func aLongHandsFreeSessionRecordsUntilTheNextPress(span: Double) {
        var shell = Shell()
        shell.run(doubleTap)
        shell.idle(until: t(span))
        #expect(shell.machine == .handsFree(captureStart: t(0)))
        #expect(shell.machine.showsListening)
        #expect(shell.machine.deadline(shell.timing) == nil)
        #expect(shell.commands == [.start])
        shell.run([.hotkeyDown(t(span)), .hotkeyUp(t(span + 0.1))])
        #expect(shell.machine == .idle)
        #expect(shell.commands == [.start, .finish])
    }

    @Test(arguments: longSpans) func aLongHandsFreeSessionEndsOnStop(span: Double) {
        var shell = Shell()
        shell.run(doubleTap + [.stopClicked(t(span))])
        #expect(shell.machine == .idle)
        #expect(shell.commands == [.start, .finish])
    }

    @Test(arguments: longSpans) func aLongHandsFreeSessionEndsOnCancel(span: Double) {
        var shell = Shell()
        shell.run(doubleTap + [.cancelClicked(t(span))])
        #expect(shell.machine == .idle)
        #expect(shell.commands == [.start, .cancel])
    }

    @Test(arguments: longSpans) func escapeCancelsALongHandsFreeSessionAndIsConsumed(span: Double) {
        var shell = Shell()
        shell.run(doubleTap)
        shell.idle(until: t(span))
        var machine = shell.machine
        #expect(machine.handle(.otherKey(t(span), isEscape: true), timing: HotkeyTiming())
            == HotkeyStep([.cancel], consumeEvent: true))
        #expect(machine == .idle)
    }

    @Test(arguments: longSpans) func aTapThenALongHoldFinishesOnTheRelease(span: Double) {
        var shell = Shell()
        shell.run([.hotkeyDown(t(0)), .hotkeyUp(t(0.1)), .hotkeyDown(t(0.3))])
        shell.idle(until: t(span))
        #expect(shell.machine == .pressedAgain(captureStart: t(0), since: t(0.3)))
        #expect(shell.machine.deadline(shell.timing) == nil)
        shell.run([.hotkeyUp(t(span))])
        #expect(shell.machine == .idle)
        #expect(shell.commands == [.start, .finish])
    }

    @Test func lateTicksNeverEndALongCapture() {
        for start in [doubleTap, [KeyInput.hotkeyDown(t(0)), .tick(t(0.12))], [.hotkeyDown(t(0)), .hotkeyUp(t(0.1)), .hotkeyDown(t(0.3))]] {
            var machine = HotkeyMachine.idle
            let timing = HotkeyTiming()
            for input in start { _ = machine.handle(input, timing: timing) }
            let before = machine
            for seconds in [599.0, 600, 601, hour, 24 * hour] {
                #expect(machine.handle(.tick(t(seconds)), timing: timing) == HotkeyStep())
            }
            #expect(machine == before)
        }
    }

    @Test func onlyTheBarDelayAndTheDoubleTapWindowScheduleATimer() {
        let timing = HotkeyTiming()
        #expect(HotkeyMachine.pressed(since: t(0), shown: false).deadline(timing) == t(0) + timing.barDelay)
        #expect(HotkeyMachine.tapped(captureStart: t(0), releasedAt: t(0.1), shown: true).deadline(timing)
            == t(0.1) + timing.doubleTapWindow)
        let untimed: [HotkeyMachine] = [.idle, .awaitingRelease, .pressed(since: t(0), shown: true),
                                        .pressedAgain(captureStart: t(0), since: t(0.3)), .handsFree(captureStart: t(0))]
        for phase in untimed { #expect(phase.deadline(timing) == nil) }
    }

    @Test func theTapWindowStillCancelsAfterAnHourOfQuiet() {
        var shell = Shell()
        shell.run([.hotkeyDown(t(0)), .hotkeyUp(t(0.1))])
        shell.idle(until: t(hour))
        #expect(shell.machine == .idle)
        #expect(shell.commands == [.start, .cancel])
    }
}
