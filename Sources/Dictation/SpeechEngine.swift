import DictationCore
import FluidAudio
import Foundation
import os
import Synchronization

/// Audio still being captured. It only grows while one capture lasts. The engine reads it on its worker.
protocol LiveAudio: Sendable {
    var count: Int { get }
    /// The samples of `range` that exist, so fewer when the capture ended or restarted meanwhile.
    func samples(_ range: Range<Int>) -> [Float]
}

/// The single owner of FluidAudio: download, compile, residency, vocabulary boosting, and the text finishing
/// that depends on the vocabulary. One worker task drains one job stream, and the FluidAudio objects exist only
/// as that task's locals. A warmup or preview never overlaps a transcription and a vocabulary rebuild never lands
/// mid-dictation, even though AsrManager is reentrant at its awaits.
final class SpeechEngine: Sendable {
    struct Options: Sendable {
        /// Key-down warms the model only after this much idle time.
        var warmAfterIdle = 2.0
        var models = ModelStore(directory: ModelStore.defaultDirectory)
    }

    /// Measured on the M4 mini over the bench clips: with a preview every 0.3 s, release to text stayed at
    /// p50 0.24 s, the same as without previews, because they keep the model warm.
    static let previewInterval = Duration.milliseconds(300)

    fileprivate enum Job: Sendable {
        /// Key-down: a new capture starts.
        case warm
        case configure(Vocabulary?)
        case screenNames([String])
        case preview(any LiveAudio, CheckedContinuation<String?, Never>)
        case discard
        case dictate(Recording, CheckedContinuation<Dictation, any Error>)
    }

    /// For one consumer. Keeps only the newest value.
    let statuses: AsyncStream<EngineStatus>
    private let jobs: AsyncStream<Job>.Continuation
    private let retries: AsyncStream<Void>.Continuation
    private let queuedDictations: DictationCount

    /// Starts loading at once.
    init(vocabulary: Vocabulary?, options: Options = Options()) {
        let (jobStream, jobs) = AsyncStream.makeStream(of: Job.self)
        let (retryStream, retries) = AsyncStream.makeStream(of: Void.self)
        let (statuses, status) = AsyncStream.makeStream(of: EngineStatus.self, bufferingPolicy: .bufferingNewest(1))
        let queued = DictationCount()
        (self.jobs, self.retries, self.statuses, self.queuedDictations) = (jobs, retries, statuses, queued)
        Task.detached(priority: .userInitiated) {
            await Worker.run(jobs: jobStream, retries: retryStream, vocabulary: vocabulary, options: options,
                             queued: queued, onStatus: { status.yield($0) })
        }
    }

    /// Key-down. Never blocks.
    func prepare() { jobs.yield(.warm) }

    /// Names read from the screen for the capture in progress, boosted on top of the vocabulary for its dictation
    /// only. Their rescorer builds on a task of its own while the key is held. A release that finds it unfinished
    /// cancels it and boosts with the vocabulary alone, so release never waits on the build.
    func boost(screenNames: [String]) { jobs.yield(.screenNames(screenNames)) }

    /// The words so far, without boosting, from the newest 15 s of a capture, so the cost stays flat however long
    /// it runs. Nil, without decoding, when a dictation is queued. After answering, the worker decodes any window
    /// the capture has completed, or computes its boosting window, so release pays only for the last ones.
    func preview(_ audio: any LiveAudio) async -> String? {
        await withCheckedContinuation { jobs.yield(.preview(audio, $0)) }
    }

    /// Previews every `previewInterval` until the consuming task is cancelled. A preview in flight then still
    /// finishes on the worker, and its text is dropped.
    func previews(of audio: any LiveAudio) -> AsyncStream<String> {
        AsyncStream { continuation in
            let producer = Task { [self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.previewInterval)
                    if !Task.isCancelled, let text = await preview(audio) { continuation.yield(text) }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in producer.cancel() }
        }
    }

    /// The capture ended without a dictation, so what was computed from its audio goes now rather than at the next one.
    func discard() { jobs.yield(.discard) }

    /// Release. Runs after any load or warmup ahead of it. A dictation made before the model is ready waits here
    /// with its audio in memory. After a load failure it waits for `retry()`.
    func dictate(_ recording: Recording) async throws -> Dictation {
        queuedDictations.add(1)
        return try await withCheckedThrowingContinuation { jobs.yield(.dictate(recording, $0)) }
    }

    /// Vocabulary saved or toggled. Applied between jobs, so each dictation sees one vocabulary.
    func configure(vocabulary: Vocabulary?) { jobs.yield(.configure(vocabulary)) }

    func retry() { retries.yield() }
}

/// Dictations yielded but not yet started, so a queued warmup or preview can tell that a dictation waits behind it.
private final class DictationCount: Sendable {
    private let value = Atomic<Int>(0)
    func add(_ n: Int) { value.wrappingAdd(n, ordering: .relaxed) }
    var isZero: Bool { value.load(ordering: .relaxed) == 0 }
}

private struct LogProbs: Sendable {
    var frames: [[Float]]
    var frameDuration: Double
}

/// A boosting window computed while the key was held, with the audio it came from, so release reuses it only
/// for the same audio.
private struct CachedWindow: Sendable {
    var range: Range<Int>
    var audio: [Float]
    var logProbs: LogProbs
}

/// A few seconds around a doubtful pronoun, decoded again while the key was held, with the audio it came from.
private struct CachedReplay: Sendable {
    var range: Range<Int>
    var speed: Double
    var audio: [Float]
    var replay: PronounCheck.Replay
}

/// Vocabulary boosting in two halves, which together do what `VocabularyBoostingSession.rescore` does in one call.
/// The CTC model's log-probabilities depend only on audio, so they can be computed before release. Rescoring
/// needs the final transcript.
private struct Booster: Sendable {
    private static let noTerms = CustomVocabularyContext(terms: [])

    let vocabulary: CustomVocabularyContext
    let spotter: CtcKeywordSpotter
    let rescorer: VocabularyRescorer
    let thresholds: ContextBiasingConstants.VocabSizeConfig
    let policy: CorrectionPolicy

    /// The spotter-anchored acoustic rescue is off for every vocabulary and every source of terms: it puts a term
    /// where the decoder heard words that neither spell nor sound like it, such as an everyday noun replaced by
    /// a name from the screen. `screenNames` are boosted with the vocabulary and vetted more strictly than saved terms.
    init(vocabulary: Vocabulary, screenNames: [String] = [], models: BoostingModels) {
        let combined = Vocabulary(terms: vocabulary.terms + screenNames.map { Vocabulary.Term(text: $0) },
                                  minSimilarity: vocabulary.minSimilarity)
        let tokenized = tokenizedVocabulary(combined, using: models.tokenizer)
        self.vocabulary = tokenized
        spotter = CtcKeywordSpotter(models: models.ctc, blankId: models.ctc.vocabulary.count)
        rescorer = VocabularyRescorer.create(spotter: spotter, vocabulary: tokenized,
                                             config: VocabularyRescorer.Config(spotterRescueEnabled: false),
                                             ctcTokenizer: models.tokenizer)
        thresholds = ContextBiasingConstants.rescorerConfig(forVocabSize: tokenized.terms.count)
        policy = CorrectionPolicy(vocabulary: vocabulary, screenNames: screenNames)
    }

    /// One model run over at most 15 s.
    func logProbs(_ samples: [Float]) async throws -> LogProbs {
        let result = try await spotter.spotKeywordsWithLogProbs(audioSamples: samples, customVocabulary: Self.noTerms)
        return LogProbs(frames: result.logProbs, frameDuration: result.frameDuration)
    }

    /// The whole recording's log-probabilities, run window by window the way FluidAudio runs them, reusing the
    /// windows computed while the key was held. Nil on a model failure, which turns boosting off for this
    /// dictation and nothing else.
    func logProbs(_ samples: [Float], reusing cached: [CachedWindow]) async -> LogProbs? {
        var windows: [LogProbs] = []
        for (index, range) in CtcWindows.ranges(count: samples.count).enumerated() {
            if index < cached.count, cached[index].range == range, cached[index].audio.elementsEqual(samples[range]) {
                windows.append(cached[index].logProbs)
            } else {
                guard let computed = try? await logProbs(Array(samples[range])) else { return nil }
                windows.append(computed)
            }
        }
        guard let first = windows.first else { return nil }
        return LogProbs(frames: CtcWindows.merge(windows.map(\.frames), frameDuration: first.frameDuration,
                                                 sampleRate: Recording.sampleRate),
                        frameDuration: first.frameDuration)
    }

    /// The rescored text, when the rescorer replaced anything that `CorrectionPolicy` keeps. Each refused
    /// replacement goes back to the decoder's words.
    func rescore(_ result: ASRResult, with logProbs: LogProbs) -> String? {
        guard let timings = result.tokenTimings, !timings.isEmpty, !logProbs.frames.isEmpty else { return nil }
        let output = rescorer.ctcTokenRescore(transcript: result.text, tokenTimings: timings, logProbs: logProbs.frames,
                                              frameDuration: logProbs.frameDuration, cbw: thresholds.cbw,
                                              marginSeconds: 0.5,
                                              minSimilarity: max(thresholds.minSimilarity, vocabulary.minSimilarity))
        return output.wasModified ? policy.vet(raw: result.text, boosted: output.text) : nil
    }
}

/// A rescorer for the vocabulary plus one capture's names from the screen, built off the worker.
private struct CaptureBuild {
    let names: [String]
    private let task: Task<Void, Never>
    private let built = Built()

    private final class Built: Sendable {
        let booster = Mutex<Booster?>(nil)
    }

    init(names: [String], vocabulary: Vocabulary, models: BoostingModels) {
        self.names = names
        task = Task.detached(priority: .userInitiated) { [built] in
            let started = Instant.now
            guard !Task.isCancelled else { return }
            let booster = Booster(vocabulary: vocabulary, screenNames: names, models: models)
            guard !Task.isCancelled else { return }
            built.booster.withLock { $0 = booster }
            Worker.log.info("screen names: \(names.count) terms, rescorer built in \(Instant.now - started, format: .fixed(precision: 3)) s")
        }
    }

    /// The rescorer if it is ready now. Otherwise the build is cancelled and its result dropped.
    func take() -> Booster? {
        if let booster = built.booster.withLock({ $0 }) { return booster }
        task.cancel()
        return nil
    }

    func cancel() { task.cancel() }
}

/// Exists only inside the worker task.
private struct Worker {
    /// FluidAudio rejects audio under 0.3 s. Padding to 1 s costs nothing, since it pads to 15 s internally.
    static let minimumSamples = 16_000
    static let previewSamples = 15 * 16_000

    let asr: AsrManager
    let store: ModelStore
    var boostingModels: BoostingModels?
    var booster: Booster?
    /// The vocabulary with this capture's names from the screen, building while the key is held. Nil without them.
    var capture: CaptureBuild?
    var screenNames: [String] = []
    var vocabulary: Vocabulary?
    var finisher: TextFinisher
    /// Nil until the first model run after loading, which counts as idle.
    var lastRun: Instant?
    /// Boosting windows of the capture in progress, in order from the first.
    var windows: [CachedWindow] = []
    /// Pronouns of the capture in progress decoded again, and how many windows of it had all of theirs done.
    var replays: [CachedReplay] = []
    var windowsReplayed = 0

    static func run(jobs: AsyncStream<SpeechEngine.Job>, retries: AsyncStream<Void>, vocabulary: Vocabulary?,
                    options: SpeechEngine.Options, queued: DictationCount,
                    onStatus: @escaping @Sendable (EngineStatus) -> Void) async {
        var retryRequests = retries.makeAsyncIterator()
        var worker: Worker
        while true {
            do {
                worker = try await load(vocabulary, options.models, onStatus)
                break
            } catch {
                onStatus(.failed(error.localizedDescription))
                _ = await retryRequests.next()
            }
        }
        for await job in jobs {
            switch job {
            case .warm:
                worker.boost(screenNames: [])
                let idle = worker.lastRun.map { Instant.now - $0 } ?? .infinity
                if queued.isZero, idle >= options.warmAfterIdle { await worker.warm() }
            case .configure(let vocabulary):
                await worker.reconfigure(vocabulary, onStatus)
            case .screenNames(let names):
                if queued.isZero { worker.boost(screenNames: names) }
            case .preview(let audio, let continuation):
                guard queued.isZero else {
                    continuation.resume(returning: nil)
                    break
                }
                continuation.resume(returning: await worker.preview(audio))
                if queued.isZero { await worker.computeCompletedWindow(of: audio) }
            case .discard:
                (worker.windows, worker.replays, worker.windowsReplayed) = ([], [], 0)
                await worker.asr.forgetDecodedAhead()
            case .dictate(let recording, let continuation):
                queued.add(-1)
                do { continuation.resume(returning: try await worker.transcribe(recording)) } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    static func load(_ vocabulary: Vocabulary?, _ store: ModelStore,
                     _ onStatus: @escaping @Sendable (EngineStatus) -> Void) async throws -> Worker {
        onStatus(.loading(.compiling))
        // Fractions run 0 to 0.5 while downloading and 0.5 to 1 while compiling. A cached model reports 0.5.
        let models = try await store.speechModels(progress: { progress in
            let fraction = progress.fractionCompleted
            onStatus(.loading(fraction < 0.5 ? .downloading(fraction: fraction / 0.5) : .compiling))
        })
        let asr = AsrManager(config: ASRConfig(tdtConfig: TdtConfig(blankId: AsrModelVersion.v2.blankId),
                                               encoderHiddenSize: AsrModelVersion.v2.encoderHiddenSize))
        try await asr.loadModels(models)
        var worker = Worker(asr: asr, store: store, finisher: TextFinisher(vocabulary: vocabulary))
        await worker.reconfigure(vocabulary, onStatus)
        return worker
    }

    /// Only canonical terms go to FluidAudio. Aliases stay deterministic, in TextFinisher, because the bakeoff
    /// measured boosting without them. A CTC failure turns boosting off and nothing else.
    mutating func reconfigure(_ vocabulary: Vocabulary?, _ onStatus: @Sendable (EngineStatus) -> Void) async {
        let terms = vocabulary?.terms.map(\.text) ?? []
        finisher = TextFinisher(vocabulary: vocabulary, everydayWords: await MainActor.run { Spelling.everydayWords(terms) })
        self.vocabulary = vocabulary
        booster = nil
        windows = []
        defer { boost(screenNames: screenNames) }
        guard let vocabulary, !vocabulary.terms.isEmpty else {
            onStatus(.ready(boosting: .off))
            return
        }
        do {
            let models: BoostingModels
            if let loaded = boostingModels {
                models = loaded
            } else {
                onStatus(.loading(.preparingVocabulary))
                models = try await store.boostingModels()
                boostingModels = models
            }
            booster = Booster(vocabulary: vocabulary, models: models)
            onStatus(.ready(boosting: .on(terms: vocabulary.terms.count)))
        } catch {
            onStatus(.ready(boosting: .unavailable(error.localizedDescription)))
        }
    }

    /// Boosting must be on, so names from the screen never download or load the boosting model by themselves.
    mutating func boost(screenNames names: [String]) {
        screenNames = names
        capture?.cancel()
        capture = nil
        guard !names.isEmpty, booster != nil, let vocabulary, let boostingModels else { return }
        capture = CaptureBuild(names: names, vocabulary: vocabulary, models: boostingModels)
    }

    static let log = Logger(subsystem: "com.hunterbohm.dictation", category: "dictation")

    /// One second of silence through both models, so the next dictation finds them awake.
    mutating func warm() async {
        let silence = [Float](repeating: 0, count: Self.minimumSamples)
        _ = try? await decode(silence)
        if let booster { _ = try? await booster.logProbs(silence) }
        lastRun = .now
    }

    mutating func preview(_ audio: any LiveAudio) async -> String? {
        let end = audio.count
        guard end > 0 else { return nil }
        defer { lastRun = .now }
        guard let result = try? await decode(Self.padded(audio.samples(max(0, end - Self.previewSamples)..<end))) else {
            return nil
        }
        return finisher.finish(raw: result.text, boosted: nil)
    }

    /// At most one window per call, so a release waits on at most one. Windows of an earlier capture are dropped
    /// once a new capture no longer matches them. A closed capture reads as empty, and its windows stay for the
    /// dictation queued behind this preview.
    mutating func computeCompletedWindow(of audio: any LiveAudio) async {
        let count = audio.count
        guard count > 0 else { return }
        if (try? await asr.decodeAhead(available: count) { audio.samples($0) }) == true { return }
        if await computeBoostingWindow(of: audio, count: count) { return }
        if (try? await asr.decodeGapAhead()) == true { return }
        await computeReplay(of: audio, count: count)
    }

    /// Runs the pronoun check on the words so far, up to the first replay it asks for that is not decoded yet.
    private mutating func computeReplay(of audio: any LiveAudio, count: Int) async {
        guard let ahead = await asr.wordsAhead, let last = ahead.result.tokenTimings?.last else { return }
        if ahead.windows < windowsReplayed { (replays, windowsReplayed) = ([], 0) }
        guard ahead.windows > windowsReplayed else { return }
        // A window that reaches the last word would end elsewhere once more words follow.
        let settled = Int(last.startTime * Recording.sampleRate)
        var computed: CachedReplay?
        _ = await checkPronouns(ahead.result, sampleCount: count) { range, speed in
            guard range.upperBound <= settled, computed == nil else { return nil }
            let samples = audio.samples(range)
            if let known = replays.last(where: { $0.range == range && $0.speed == speed }), known.audio == samples { return known.replay }
            guard samples.count == range.count, let replay = await decodeAgain(samples, speed: speed) else { return nil }
            computed = CachedReplay(range: range, speed: speed, audio: samples, replay: replay)
            return replay
        }
        if let computed { replays.append(computed) } else { windowsReplayed = ahead.windows }
    }

    private mutating func computeBoostingWindow(of audio: any LiveAudio, count: Int) async -> Bool {
        guard let booster else { return false }
        if let last = windows.last, count < last.range.upperBound { windows = [] }
        guard CtcWindows.window(windows.count).upperBound <= count else { return false }
        if let last = windows.last, !audio.samples(last.range).elementsEqual(last.audio) { windows = [] }
        let range = CtcWindows.window(windows.count)
        let samples = audio.samples(range)
        guard samples.count == range.count, let logProbs = try? await booster.logProbs(samples) else { return false }
        windows.append(CachedWindow(range: range, audio: samples, logProbs: logProbs))
        return true
    }

    /// The boosting model runs alongside the decode, since it needs only the audio and the two models share no
    /// state. Rescoring waits for both.
    mutating func transcribe(_ recording: Recording) async throws -> Dictation {
        let started = Instant.now
        let captureBooster = capture?.take(), screenTerms = captureBooster == nil ? 0 : screenNames.count
        defer {
            lastRun = .now
            (windows, replays, windowsReplayed) = ([], [], 0)
            boost(screenNames: [])
        }
        let samples = Self.padded(recording.samples)
        let booster = captureBooster ?? booster, cached = windows
        async let logProbs = booster?.logProbs(samples, reusing: cached)
        let result: ASRResult
        do {
            do { result = try await decode(samples) } catch { result = try await decode(samples) }
        } catch {
            await asr.forgetDecodedAhead()
            throw error
        }
        await asr.forgetDecodedAhead()
        let decoded = Instant.now
        var boosted: String?
        if let booster, let logProbs = await logProbs { boosted = booster.rescore(result, with: logProbs) }
        // Use local alignment even on short clips when a dictionary edit may have moved word boundaries.
        // A pronoun edit lands only if the neighboring words still match.
        let whole = samples.count <= Int(PronounCheck.wholeReplaySeconds * Recording.sampleRate)
        var pronouns = PronounCheck.Outcome()
        if whole, boosted == nil {
            boosted = await checkPronoun(result, samples: samples)
        } else {
            pronouns = await checkPronouns(result, sampleCount: samples.count) { [replays] range, speed in
                let audio = Array(samples[range])
                if let known = replays.last(where: { $0.range == range && $0.speed == speed }), known.audio == audio { return known.replay }
                return await decodeAgain(audio, speed: speed)
            }
        }
        let rescored = Instant.now
        let text: String
        // Pronoun edits keep every word boundary and mark, so the finisher needs no second alignment of raw and
        // edited text.
        if !pronouns.edits.isEmpty,
           let edited = PronounCheck.apply(pronouns.edits, raw: result.text,
                                           onto: boosted.map { PunctuationRestore.restore(raw: result.text, boosted: $0) } ?? result.text) {
            boosted = edited
            text = finisher.finish(raw: edited, boosted: nil)
        } else {
            text = finisher.finish(raw: result.text, boosted: boosted)
        }
        let finished = Instant.now
        var dictation = Dictation(text: text, raw: result.text, boosted: boosted, waited: started - recording.releasedAt,
                         decode: decoded - started, rescore: rescored - decoded, finish: finished - rescored, screenTerms: screenTerms,
                         tokens: (result.tokenTimings ?? []).map { TimedToken(text: $0.token, start: $0.startTime, end: $0.endTime) },
                         properNouns: finisher.properNouns)
        dictation.pronounWindows = pronouns.replayed
        dictation.lastPronounWindowEnd = pronouns.lastWindowEnd
        return dictation
    }

    private func checkPronoun(_ result: ASRResult, samples: [Float]) async -> String? {
        guard let timings = result.tokenTimings,
              timings.contains(where: { $0.confidence < 0.85 && [" I"," it"," It","I","It"].contains($0.token) }),
              let candidate = PronounCheck.candidate(text: result.text,
                tokens: timings.map { TimedToken(text: $0.token, start: $0.startTime, end: $0.endTime) },
                confidence: timings.map(\.confidence)) else { return nil }
        func support(at speed: Double) async -> Double? {
            guard !Task.isCancelled,
                  let replay = try? await decode(PronounCheck.resample(samples, speed: speed)),
                  let pieces = replay.tokenTimings else { return nil }
            return candidate.support(text: replay.text,
                tokens: pieces.map { TimedToken(text: $0.token, start: $0.startTime, end: $0.endTime) },
                confidence: pieces.map(\.confidence), speed: speed)
        }
        guard let slower = await support(at: PronounCheck.slower),
              let faster = await support(at: PronounCheck.faster) else { return nil }
        return candidate.confirmed(slowerScore: slower, fasterScore: faster)
    }

    /// Every separated weak pronoun of a long recording, each replayed on a few seconds of audio around it.
    private func checkPronouns(_ result: ASRResult, sampleCount: Int,
                               replay: (Range<Int>, Double) async -> PronounCheck.Replay?) async -> PronounCheck.Outcome {
        guard let timings = result.tokenTimings else { return PronounCheck.Outcome() }
        return await PronounCheck.recheck(
            text: result.text, tokens: timings.map { TimedToken(text: $0.token, start: $0.startTime, end: $0.endTime) },
            confidence: timings.map(\.confidence), sampleCount: sampleCount, replay: replay)
    }

    private func decodeAgain(_ samples: [Float], speed: Double) async -> PronounCheck.Replay? {
        guard !Task.isCancelled, let replay = try? await decode(Self.padded(PronounCheck.resample(samples, speed: speed))),
              let pieces = replay.tokenTimings else { return nil }
        return PronounCheck.Replay(text: replay.text,
                                   tokens: pieces.map { TimedToken(text: $0.token, start: $0.startTime, end: $0.endTime) },
                                   confidence: pieces.map(\.confidence))
    }

    private static func padded(_ samples: [Float]) -> [Float] {
        samples.count < minimumSamples ? samples + [Float](repeating: 0, count: minimumSamples - samples.count) : samples
    }

    private func decode(_ samples: [Float]) async throws -> ASRResult {
        var state = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
        return try await asr.transcribe(samples, decoderState: &state)
    }
}
