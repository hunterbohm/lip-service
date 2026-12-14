/// Decides, at key-up, when the samples still on their way from the device have arrived. A tap delivers about 100 ms
/// at a time, so the words spoken just before release are in a buffer that lands after it. The drain waits until a
/// buffer that ends at or after release has arrived, or the limit passes, whichever is first.
public struct TailDrain: Sendable {
    public let releasedAt: Instant
    public let limit: Double

    public init(releasedAt: Instant, limit: Double = 0.15) {
        (self.releasedAt, self.limit) = (releasedAt, limit)
    }

    /// True when waiting longer cannot help: audio reached release, the limit passed, or no audio came in time.
    public func isDone(audioEnd: Instant?, now: Instant) -> Bool {
        if let audioEnd, audioEnd >= releasedAt { return true }
        return now - releasedAt >= limit
    }

    /// `samples`, recorded at `sampleRate` and ending at `audioEnd`, without what was recorded after release.
    public func trimmed(_ samples: [Float], audioEnd: Instant?, sampleRate: Double = Recording.sampleRate) -> [Float] {
        guard let audioEnd, audioEnd > releasedAt else { return samples }
        let extra = Int(((audioEnd - releasedAt) * sampleRate).rounded())
        return Array(samples.dropLast(min(max(extra, 0), samples.count)))
    }
}

/// Watches a started capture for its first audio. A device can start and then deliver nothing, which reads as a
/// dictation that heard nothing, so a capture without audio by `limit` restarts once on a fresh engine, and a
/// second silence ends it with a reason.
public struct FirstAudioWatch: Sendable {
    public enum Verdict: Equatable, Sendable {
        case fine
        case restart
        case fail
    }

    public let limit: Double

    public init(limit: Double = 2.0) { self.limit = limit }

    public func verdict(startedAt: Instant, firstAudio: Instant?, now: Instant, alreadyRestarted: Bool) -> Verdict {
        guard firstAudio == nil, now - startedAt >= limit else { return .fine }
        return alreadyRestarted ? .fail : .restart
    }

    /// The message when a started capture got no audio at all, naming the device when it is known.
    public static func silentMessage(name: String?) -> String {
        "No sound arrived from \(name ?? "the microphone"). Check it, then dictate again."
    }
}
