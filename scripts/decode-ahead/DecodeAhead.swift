/// The windows of a recording still being made that were decoded before it ended, and the audio they were decoded from.
struct DecodedAhead: Sendable {
    /// The recording from its start to the end of the last window decoded.
    var audio: [Float] = []
    /// In order from the first.
    var windows: [[ChunkProcessor.TokenWindow]] = []
    /// Short windows decoded a second time, around gaps between words, by the samples of each.
    var gaps: [Range<Int>: ChunkProcessor.Decoded] = [:]
    /// How many windows had every gap in them looked at.
    var windowsRepaired = 0
    /// The words of those windows, up to where the next one can still change them.
    var words: ASRResult?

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

    /// Decodes one of the gaps between words that `transcribe` decodes a second time, and keeps it. Returns whether it did.
    ///
    /// After joining the windows, `ChunkProcessor.repairSeamGaps` looks for dropped words in every gap that is not silent.
    /// Pauses in a noisy room are such gaps, so a long dictation there costs as many decodes again as it has pauses. This
    /// runs that same search on the windows so far and decodes the first gap it asks for. The search at the end asks for
    /// the same ones, and decodes any that differ.
    public func decodeGapAhead() async throws -> Bool {
        let count = decodedAhead.windows.count
        guard seamGapRepair, count > decodedAhead.windowsRepaired else { return false }
        let frame = ASRConstants.samplesPerEncoderFrame
        let places = (0...count).map(aheadWindow)
        do {
            let tokens = try await ChunkProcessor(audioSamples: decodedAhead.audio).findGaps(
                in: decodedAhead.windows, places: places.map { .init(decodeStart: $0.start / frame, end: $0.range.upperBound / frame) },
                using: self)
            decodedAhead.windowsRepaired = count
            decodedAhead.words = processTranscriptionResult(
                tokenIds: tokens.map(\.token), timestamps: tokens.map(\.timestamp), confidences: tokens.map(\.confidence),
                tokenDurations: tokens.map(\.duration), encoderSequenceLength: 0, audioSampleCount: decodedAhead.audio.count,
                processingTime: 0)
            return false
        } catch let gap as GapNotDecoded {
            var state = TdtDecoderState.make(decoderLayers: decoderLayerCount)
            state.reset()
            let decoded = try await ChunkProcessor.transcribeChunk(
                samples: Array(decodedAhead.audio[gap.range]), contextSamples: 0, chunkStart: gap.range.lowerBound, isLastChunk: false,
                using: self, decoderState: &state, maxModelSamples: ASRConstants.maxModelSamples)
            decodedAhead.gaps[gap.range] = decoded
            return true
        }
    }

    /// The words so far that later audio cannot change, once every gap in them was looked at, and how many windows they
    /// come from.
    public var wordsAhead: (result: ASRResult, windows: Int)? {
        decodedAhead.words.map { ($0, decodedAhead.windowsRepaired) }
    }

    /// The decode of a window around a gap, if it was done ahead from the same audio.
    func decodedGap(_ range: Range<Int>, audio: [Float]) -> ChunkProcessor.Decoded? {
        guard let decoded = decodedAhead.gaps[range], decodedAhead.holds(audio, at: range) else { return nil }
        return decoded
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

/// The first gap a search ahead asked for that is not decoded yet.
struct GapNotDecoded: Error {
    let range: Range<Int>
}

extension ChunkProcessor {
    typealias Decoded = (tokens: [Int], timestamps: [Int], confidences: [Float], durations: [Int])

    /// Joins the windows as `process` does and searches the result for gaps, throwing `GapNotDecoded` at the first one that
    /// is not decoded yet. `places` has one more window, the next, whose words can still change what comes after its start.
    /// Returns the words before that.
    func findGaps(in windows: [[TokenWindow]], places: [WindowFrames], using manager: AsrManager) async throws -> [TokenWindow] {
        let vocabulary = await manager.vocabulary, modelVersion = await manager.modelVersion
        let safeIds = Self.spliceSafeTokenIds(vocabulary: vocabulary, modelVersion: modelVersion)
        let caseVariantIds = Self.caseVariantCanonicalIds(vocabulary: vocabulary)
        let realigns = await manager.seamTimingRealignment
        var tokens = windows[0]
        for index in windows.indices.dropFirst() {
            tokens = mergeChunks(tokens, windows[index], spliceSafeTokenIds: safeIds, caseVariantIds: caseVariantIds,
                                 seam: realigns ? SeamWindows(left: places[index - 1], right: places[index]) : nil)
        }
        tokens = collapseSeamWordDuplicates(Self.enforceMonotonicTimestamps(tokens), vocabulary: vocabulary)
        tokens = Array(tokens.prefix(while: { $0.timestamp < places[windows.count].decodeStart }))
        guard tokens.count > 1 else { return tokens }
        return try await repairSeamGaps(
            in: tokens, using: [manager], decoderLayers: await manager.decoderLayerCount, maxModelSamples: ASRConstants.maxModelSamples,
            ladderSeconds: [], minGapSeconds: await manager.seamGapRepairMinGapSeconds, speechRmsThreshold: try adaptiveSpeechRmsThreshold(),
            spliceSafeTokenIds: safeIds, vocabulary: vocabulary, language: nil, onlyDecoded: true)
    }
}
