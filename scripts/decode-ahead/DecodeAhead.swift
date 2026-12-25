/// A window of a recording still being made, decoded before the recording ends, with the audio it was decoded from.
struct DecodedWindow: Sendable {
    let range: Range<Int>
    let audio: [Float]
    let tokens: [ChunkProcessor.TokenWindow]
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
        if let last = decodedAhead.last, available < last.range.upperBound { decodedAhead = [] }
        let layout = ChunkProcessor(audioSamples: []).chunkLayout(melChunkContext: true, modelVersion: modelVersion)
        func range(_ index: Int) -> Range<Int> {
            let start = index * layout.strideSamples
            return max(0, start - layout.melContextSamples)..<(start + layout.chunkSamples)
        }
        // Up to 15 s is decoded in one piece, so its first window would go unused.
        guard available > max(range(decodedAhead.count).upperBound, ASRConstants.maxModelSamples) else { return false }
        if let last = decodedAhead.last, samples(last.range) != last.audio { decodedAhead = [] }

        let index = decodedAhead.count
        let window = range(index)
        let audio = samples(window)
        guard audio.count == window.count else { return false }
        let start = index * layout.strideSamples
        var state = TdtDecoderState.make(decoderLayers: decoderLayerCount)
        state.reset()
        let decoded = try await ChunkProcessor.transcribeChunk(
            samples: audio, contextSamples: start - window.lowerBound, chunkStart: start, isLastChunk: false, using: self,
            decoderState: &state, maxModelSamples: ASRConstants.maxModelSamples)
        let count = decoded.tokens.count
        guard decoded.timestamps.count == count, decoded.confidences.count == count else { return false }
        let durations = decoded.durations.count == count ? decoded.durations : Array(repeating: 0, count: count)
        decodedAhead.append(DecodedWindow(range: window, audio: audio, tokens: (0..<count).map {
            (token: decoded.tokens[$0], timestamp: decoded.timestamps[$0], confidence: decoded.confidences[$0], duration: durations[$0])
        }))
        return true
    }

    /// Lets go of the windows decoded ahead and their audio.
    public func forgetDecodedAhead() { decodedAhead = [] }

    /// The tokens of a window decoded ahead, if its place and audio are the ones asked for.
    func decodedAhead(_ index: Int, range: Range<Int>, audio: [Float]) -> [ChunkProcessor.TokenWindow]? {
        guard decodedAhead.indices.contains(index), decodedAhead[index].range == range, decodedAhead[index].audio == audio else {
            return nil
        }
        return decodedAhead[index].tokens
    }
}
