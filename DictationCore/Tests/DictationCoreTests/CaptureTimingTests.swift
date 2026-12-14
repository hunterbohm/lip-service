import Testing
@testable import DictationCore

@Suite("Capture timing") struct CaptureTimingTests {
    @Test func tailDrainWaitsForAudioThatReachesRelease() {
        let drain = TailDrain(releasedAt: Instant(seconds: 100), limit: 0.15)
        #expect(!drain.isDone(audioEnd: Instant(seconds: 99.92), now: Instant(seconds: 100.01)))
        #expect(drain.isDone(audioEnd: Instant(seconds: 100), now: Instant(seconds: 100.01)))
        #expect(drain.isDone(audioEnd: Instant(seconds: 100.02), now: Instant(seconds: 100.03)))
    }

    @Test func tailDrainIsBounded() {
        let drain = TailDrain(releasedAt: Instant(seconds: 100), limit: 0.15)
        #expect(!drain.isDone(audioEnd: Instant(seconds: 99.5), now: Instant(seconds: 100.14)))
        #expect(drain.isDone(audioEnd: Instant(seconds: 99.5), now: Instant(seconds: 100.15)))
    }

    @Test func tailDrainWithNoAudioStillHasADeadline() {
        let drain = TailDrain(releasedAt: Instant(seconds: 100))
        #expect(!drain.isDone(audioEnd: nil, now: Instant(seconds: 100)))
        #expect(drain.isDone(audioEnd: nil, now: Instant(seconds: 100.16)))
    }

    @Test func trimmingDropsOnlyAudioRecordedAfterRelease() {
        let drain = TailDrain(releasedAt: Instant(seconds: 10))
        let samples = [Float](repeating: 0.5, count: 1_600)
        #expect(drain.trimmed(samples, audioEnd: Instant(seconds: 10.05), sampleRate: 16_000).count == 800)
        #expect(drain.trimmed(samples, audioEnd: Instant(seconds: 10), sampleRate: 16_000).count == 1_600)
        #expect(drain.trimmed(samples, audioEnd: Instant(seconds: 9.9), sampleRate: 16_000).count == 1_600)
        #expect(drain.trimmed(samples, audioEnd: nil, sampleRate: 16_000).count == 1_600)
    }

    @Test func trimmingNeverGoesBelowEmpty() {
        let drain = TailDrain(releasedAt: Instant(seconds: 10))
        #expect(drain.trimmed([0.1, 0.2], audioEnd: Instant(seconds: 11), sampleRate: 16_000).isEmpty)
    }

    @Test func firstAudioWatchRestartsOnceThenFails() {
        let watch = FirstAudioWatch(limit: 2)
        let start = Instant(seconds: 10)
        #expect(watch.verdict(startedAt: start, firstAudio: nil, now: Instant(seconds: 11.9), alreadyRestarted: false) == .fine)
        #expect(watch.verdict(startedAt: start, firstAudio: nil, now: Instant(seconds: 12), alreadyRestarted: false) == .restart)
        #expect(watch.verdict(startedAt: start, firstAudio: nil, now: Instant(seconds: 12), alreadyRestarted: true) == .fail)
    }

    @Test func firstAudioWatchIgnoresACaptureThatHeardSomething() {
        let watch = FirstAudioWatch(limit: 2)
        let start = Instant(seconds: 10)
        #expect(watch.verdict(startedAt: start, firstAudio: Instant(seconds: 10.1), now: Instant(seconds: 30), alreadyRestarted: false) == .fine)
        #expect(watch.verdict(startedAt: start, firstAudio: Instant(seconds: 10.1), now: Instant(seconds: 30), alreadyRestarted: true) == .fine)
    }

    @Test func silentMessageNamesTheDeviceWhenKnown() {
        #expect(FirstAudioWatch.silentMessage(name: "USB Microphone").contains("USB Microphone"))
        #expect(FirstAudioWatch.silentMessage(name: nil).contains("the microphone"))
    }
}
