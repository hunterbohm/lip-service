/// The windows of a recording still being made that were decoded before it ended, and the audio they were decoded from.
struct DecodedAhead: Sendable {
    /// The recording from its start to the end of the last window decoded.
    var audio: [Float] = []
    /// In order from the first.
    var windows: [[ChunkProcessor.TokenWindow]] = []

    func holds(_ samples: [Float], at range: Range<Int>) -> Bool {
        range.upperBound <= audio.count && audio[range].elementsEqual(samples)
    }
}

extension AsrManager {
    /// Decodes the next window of a recording still being made and keeps it for `transcribe`. Returns whether it did.
    ///
    /// `ChunkProcessor` cuts a recording longer than 15 s into windows and decodes each from a fresh decoder state, so
    /// every window but the last depends only on its own audio and is final once the recording has passed its end.
    /// `transcribe` uses one only for the same audio, and decodes the rest as before. This works for a model whose
    /// windows start at fixed places, as Parakeet v2's do. Other models pick each start from the audio around it.
    ///
    /// - Parameters:
    ///   - available: How many samples the recording has so far.
    ///   - samples: The samples of a range, or fewer if the recording ended or another began.
    public func decodeAhead(available: Int, samples: @Sendable (Range<Int>) -> [Float]) async throws -> Bool {
        guard melChunkContext, !hasEncoderLadder, !ChunkProcessor.supportsSuppressedPrefix(modelVersion) else { return false }
        // Shorter than what was decoded, so another recording has begun.
        if available < decodedAhead.audio.count { decodedAhead = DecodedAhead() }
        // Up to 15 s is decoded in one piece, so its first window would go unused.
        guard available > max(aheadWindow(decodedAhead.windows.count).range.upperBound, ASRConstants.maxModelSamples) else { return false }
        if !decodedAhead.windows.isEmpty {
            let last = aheadWindow(decodedAhead.windows.count - 1).range
            if !decodedAhead.holds(samples(last), at: last) { decodedAhead = DecodedAhead() }
        }

        let (start, window) = aheadWindow(decodedAhead.windows.count)
        let audio = samples(window)
        guard audio.count == window.count else { return false }
        var state = TdtDecoderState.make(decoderLayers: decoderLayerCount)
        state.reset()
        let decoded = try await ChunkProcessor.transcribeChunk(
            samples: audio, contextSamples: start - window.lowerBound, chunkStart: start, isLastChunk: false, using: self,
            decoderState: &state, maxModelSamples: ASRConstants.maxModelSamples)
        let count = decoded.tokens.count
        guard decoded.timestamps.count == count, decoded.confidences.count == count else { return false }
        let durations = decoded.durations.count == count ? decoded.durations : Array(repeating: 0, count: count)
        decodedAhead.audio += audio[(decodedAhead.audio.count - window.lowerBound)...]
        decodedAhead.windows.append((0..<count).map {
            (token: decoded.tokens[$0], timestamp: decoded.timestamps[$0], confidence: decoded.confidences[$0], duration: durations[$0])
        })
        return true
    }

    /// Lets go of the windows decoded ahead and their audio.
    public func forgetDecodedAhead() { decodedAhead = DecodedAhead() }

    /// The tokens of a window decoded ahead, if its place and audio are the ones asked for.
    func decodedAhead(_ index: Int, range: Range<Int>, audio: [Float]) -> [ChunkProcessor.TokenWindow]? {
        guard decodedAhead.windows.indices.contains(index), range == aheadWindow(index).range, decodedAhead.holds(audio, at: range)
        else { return nil }
        return decodedAhead.windows[index]
    }

    /// Where a window's own words start, and the samples it is decoded from. `ChunkProcessor.planWindows` puts every window
    /// but the last at the same place.
    private func aheadWindow(_ index: Int) -> (start: Int, range: Range<Int>) {
        let layout = ChunkProcessor(audioSamples: []).chunkLayout(melChunkContext: true, modelVersion: modelVersion)
        let start = index * layout.strideSamples
        return (start, max(0, start - layout.melContextSamples)..<(start + layout.chunkSamples))
    }
}
