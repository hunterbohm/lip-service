import AudioToolbox
import AVFoundation
import CatchException
import CoreAudio
import DictationCore
import os
import Synchronization

/// The single owner of the input device. Audio lives in memory only. The engine starts and stops on its own
/// queue, because a start can block for hundreds of milliseconds and the key tap shares the main thread.
@MainActor final class Microphone {
    private let sink = SampleSink()
    private var device: InputDevice
    private var capturing = false
    private var generation = 0
    /// The capture in progress, or the last one. A `finish` given it ends only that capture.
    var captureID: Int { generation }
    /// Each device's tap feeds the sink only while that device is the current one, so a replaced device whose stuck
    /// start returns late never adds audio to a later capture.
    private var deviceToken = 0
    /// The capture whose device was already replaced once, for a stall or a silent start, so a second one ends it instead.
    private var replacedFor: Int?
    /// Replaced devices, kept so freeing one never races AVFAudio's callbacks once its stuck call returns.
    private var stuck: [InputDevice] = []
    private var startedAt = Instant.now
    /// When the current device was asked to start, for the first-audio watch.
    private var deviceStartedAt = Instant.now
    /// A `finish` still waiting for the tail of its capture, which the next `start` completes first.
    private var pendingFinish: (generation: Int, releasedAt: Instant)?
    /// Recordings a `start` completed for a waiting `finish`, by generation.
    private var finished: [Int: Recording] = [:]
    private let log = Logger(subsystem: "com.hunterbohm.dictation", category: "microphone")
    /// A start that failed after `start(from:)` returned, a capture that got no audio, or a restart after a device change
    /// that failed. The capture is already cancelled when it is called.
    var onFailure: ((any Error) -> Void)?
    /// Where this capture records from, when it starts and again when a device change restarts it.
    var onSource: ((MicrophoneSource) -> Void)?

    /// The voice in 10 ms hops, for the bar's waves and the talk island.
    var voice: VoiceTap { sink.voice }

    /// The capture in progress, for previews while the key is held.
    var audio: any LiveAudio { sink }

    /// When the first sample of the capture in progress was recorded.
    var firstAudio: Instant? { sink.firstAudio }

    /// How many replaced engines the device keeps alive. `--mic-start` prints it.
    var enginesKept: Int { device.enginesKept }

    init() {
        device = InputDevice(feeding: sink, token: 0)
        sink.adopt(0)
    }

    static var accessDenied: Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        return status == .denied || status == .restricted
    }

    /// Posted when the user allows the microphone, so the engine can be readied before the first dictation.
    nonisolated static let accessGranted = Notification.Name("com.hunterbohm.dictation.microphoneAccessGranted")

    /// Asks at launch, so the first dictation is not spent on the permission prompt.
    static func requestAccessIfNeeded() {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined else { return }
        Task {
            if await AVCaptureDevice.requestAccess(for: .audio) { NotificationCenter.default.post(name: accessGranted, object: nil) }
        }
    }

    /// Readies the device `choice` records from, so the next start only starts it. Each stop readies it again.
    func prepare(_ choice: MicrophoneChoice) { device.prepare(choice) }

    /// Throws without permission. A missing input device, an engine error, or a start that gets no audio arrives later,
    /// through `onFailure`.
    func start(from choice: MicrophoneChoice) throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            Self.requestAccessIfNeeded()
            throw DictationError("Allow microphone access, then dictate again.")
        default:
            throw DictationError("Microphone access is off. Turn on Lip Service in System Settings > Privacy & Security > Microphone.")
        }
        if let pending = pendingFinish, let recording = completeFinish(releasedAt: pending.releasedAt) {
            finished[pending.generation] = recording
        }
        if capturing { cancel() }
        generation += 1
        let current = generation
        capturing = true
        startedAt = .now
        sink.open()
        startDevice(from: choice, generation: current)
    }

    /// A start the device's queue has not begun by then is behind a call into CoreAudio that never returns.
    private static let stallLimit = 1.0
    private static let firstAudioWatch = FirstAudioWatch(limit: 2.0)

    /// Reports from a device count only while it is the current one, so a replaced device cannot fail or redirect the
    /// capture that replaced it.
    private func startDevice(from choice: MicrophoneChoice, generation current: Int) {
        deviceStartedAt = .now
        let token = deviceToken
        device.start(from: choice, generation: current, failed: { error in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.deviceToken == token else { return }
                    self.startFailed(error, generation: current)
                }
            }
        }, selected: { source in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.deviceToken == token else { return }
                    self.selected(source, generation: current)
                }
            }
        })
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.stallLimit) { [weak self] in
            MainActor.assumeIsolated { self?.checkStall(from: choice, generation: current) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.firstAudioWatch.limit) { [weak self] in
            MainActor.assumeIsolated { self?.checkFirstAudio(from: choice, generation: current, token: token) }
        }
    }

    /// After an AirPods route change, AVAudioEngine can spin inside CoreAudio reading a format and never return, and
    /// every later start waits behind it on the device's queue. A fresh process reads the same microphone fine, so the
    /// capture moves to a fresh device and engine, and the stuck one is left to finish on its own.
    private func checkStall(from choice: MicrophoneChoice, generation checked: Int) {
        guard capturing, checked == generation, device.abandon(unlessBegun: checked) else { return }
        guard replacedFor != checked else {
            log.error("microphone still stuck after replacing it")
            replaceDevice()
            return startFailed(DictationError("The microphone stopped responding. Dictate again."), generation: checked)
        }
        log.error("microphone stuck \(Self.stallLimit, format: .fixed(precision: 1)) s after key-down, replacing it")
        restart(from: choice, generation: checked)
    }

    /// A device that started but delivers nothing reads as a dictation that heard nothing. It restarts once on a fresh
    /// device and engine, and a second silence ends the capture with a reason. A queue still stuck is `checkStall`'s.
    private func checkFirstAudio(from choice: MicrophoneChoice, generation checked: Int, token: Int) {
        guard capturing, checked == generation, token == deviceToken else { return }
        let verdict = Self.firstAudioWatch.verdict(startedAt: deviceStartedAt, firstAudio: sink.firstAudio, now: .now,
                                                   alreadyRestarted: replacedFor == checked)
        switch verdict {
        case .fine: return
        case .restart:
            log.error("no audio \(Self.firstAudioWatch.limit, format: .fixed(precision: 1)) s after starting, replacing the device")
            device.abandonNow()
            restart(from: choice, generation: checked)
        case .fail:
            log.error("still no audio after replacing the device")
            let name = device.boundName
            device.abandonNow()
            replaceDevice()
            startFailed(DictationError(FirstAudioWatch.silentMessage(name: name)), generation: checked)
        }
    }

    private func restart(from choice: MicrophoneChoice, generation current: Int) {
        replaceDevice()
        replacedFor = current
        startDevice(from: choice, generation: current)
    }

    /// Swaps in a fresh device. The old one keeps running only until its queue reaches the `end` that abandoning it
    /// queued, and its tap no longer reaches the sink.
    private func replaceDevice() {
        stuck.append(device)
        deviceToken += 1
        device = InputDevice(feeding: sink, token: deviceToken)
        sink.adopt(deviceToken)
    }

    /// Nil when not capturing or nothing arrived. Returns at once with what has arrived, for checks and live talk. A
    /// dictation's key-up should use `finish`, which keeps the last words.
    func stop(releasedAt: Instant) -> Recording? {
        guard capturing else { return nil }
        capturing = false
        if let ready = sink.firstAudio { log.info("microphone ready \(ready - self.startedAt, format: .fixed(precision: 3)) s after key-down") }
        let samples = sink.close().samples
        device.stop()
        return samples.isEmpty ? nil : Recording(samples: samples, releasedAt: releasedAt)
    }

    /// Like `stop`, but first waits, at most `tailLimit` seconds and without blocking main, for the audio the device
    /// recorded up to `releasedAt` to arrive, since the tap delivers it in chunks and the last words are in a chunk that
    /// lands after key-up. Audio recorded after release is trimmed off. A `start` during the wait completes this capture
    /// first, so its audio never mixes with the next one's. With `expectedID`, ends only that capture. Nil when not
    /// capturing, when another capture is in progress, or when nothing arrived.
    func finish(releasedAt: Instant, tailLimit: Double = 0.15, expectedID: Int? = nil) async -> Recording? {
        guard capturing, expectedID == nil || expectedID == generation else { return nil }
        capturing = false
        let mine = generation
        if let ready = sink.firstAudio { log.info("microphone ready \(ready - self.startedAt, format: .fixed(precision: 3)) s after key-down") }
        pendingFinish = (mine, releasedAt)
        let drain = TailDrain(releasedAt: releasedAt, limit: tailLimit)
        while pendingFinish?.generation == mine, !Task.isCancelled, !drain.isDone(audioEnd: sink.audioEnd, now: .now) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        if pendingFinish?.generation == mine { return completeFinish(releasedAt: releasedAt) }
        return finished.removeValue(forKey: mine)
    }

    /// Ends the capture a `finish` waits on: closes the sink, stops the device, and trims what came after release.
    private func completeFinish(releasedAt: Instant) -> Recording? {
        pendingFinish = nil
        let closed = sink.close()
        device.stop()
        let samples = TailDrain(releasedAt: releasedAt).trimmed(closed.samples, audioEnd: closed.audioEnd)
        return samples.isEmpty ? nil : Recording(samples: samples, releasedAt: releasedAt)
    }

    func cancel() {
        guard capturing else { return }
        capturing = false
        _ = sink.close()
        device.stop()
    }

    /// The samples recorded since the last call, which the capture then forgets, so a live talk that runs for minutes
    /// holds only what it has not read yet. Empty when not capturing.
    func drain() -> [Float] { capturing ? sink.take() : [] }

    private func startFailed(_ error: any Error, generation failed: Int) {
        guard capturing, failed == generation else { return }
        log.error("capture failed: \(error.localizedDescription)")
        cancel()
        onFailure?(error)
    }

    private func selected(_ source: MicrophoneSource, generation reported: Int) {
        guard capturing, reported == generation else { return }
        onSource?(source)
    }
}

/// AVAudioEngine, touched only on `queue`. An engine serves one device: a tap in the input format it first read fails once
/// that device changes rate, and an engine cannot follow a device that is replaced. So the engine for the next capture is
/// built while idle, pointed at the device it will record from, with its tap installed and prepared, and a key-down only
/// starts it, which takes about 40 ms on the Mac's microphone and 60 ms on a USB one. Building it at key-down took 75 ms
/// more. A Bluetooth microphone is not prepared, because a prepared one holds the headset in call quality. Its engine
/// waits stopped, with no tap, and a key-down arms and starts that same engine. A capture stays on the device it started
/// on until that device is gone.
private final class InputDevice: @unchecked Sendable {
    /// The device an engine points at and the format its tap takes. A device plugged back in has a new ID, so a ready
    /// engine is kept only for an equal input.
    private struct Binding {
        let input: AudioDevices.Input
        let format: AVAudioFormat
    }

    private enum Phase {
        case idle
        /// Prepared with the tap installed, not started.
        case ready(Binding)
        case running(Binding)
        /// Stopped after a Bluetooth capture, with no tap and not prepared, because a prepared engine holds the headset in
        /// call quality. The next start arms it again while it points at the same input.
        case parked(AudioDevices.Input)

        /// The binding of an engine that is prepared or running, which `end` has to stop.
        var binding: (binding: Binding, running: Bool)? {
            switch self {
            case .idle, .parked: nil
            case .ready(let binding): (binding, false)
            case .running(let binding): (binding, true)
            }
        }
    }

    private let queue = DispatchQueue(label: "com.hunterbohm.dictation.microphone", qos: .userInteractive)
    private let sink: SampleSink
    /// The sink takes this device's audio only while the token is the one it adopted.
    private let token: Int
    /// The name of the device the running capture records from, for a failure message. Read from main.
    private let runningName = Mutex<String?>(nil)
    /// Where a running capture reports a restart that failed after a configuration change.
    private var failed: (@Sendable (any Error) -> Void)?
    private var engine = AVAudioEngine()
    /// Engines replaced, never freed; see `replaceEngine`.
    private var retired: [AVAudioEngine] = []
    private let retiredCount = Atomic<Int>(0)
    /// The sink node the bar's waves are fed from. A re-arm of the same engine replaces it. After a new engine it still
    /// belongs to the retired one, and detaching a node from an engine that does not own it raises.
    private var voiceNode: AVAudioSinkNode?
    private var phase = Phase.idle
    /// What the next start records from. Nil until the first prepare or start.
    private var choice: MicrophoneChoice?
    private var selected: (@Sendable (MicrophoneSource) -> Void)?
    private var observer: (any NSObjectProtocol)?
    private var accessObserver: (any NSObjectProtocol)?
    /// The newest capture the queue has begun to start, and whether a replacement took over. One lock decides
    /// between a start the queue claims and main abandoning the device, so the two never both go ahead.
    private let claims = Mutex((begun: 0, abandoned: false))
    private var abandoned: Bool { claims.withLock { $0.abandoned } }

    init(feeding sink: SampleSink, token: Int) {
        self.sink = sink
        self.token = token
        AudioDevices.onDeviceListChange(queue: queue) { [weak self] in self?.prepareIfIdle() }
        AudioDevices.onDefaultInputChange(queue: queue) { [weak self] in self?.prepareIfIdle() }
        accessObserver = NotificationCenter.default.addObserver(forName: Microphone.accessGranted, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            queue.async { self.prepareIfIdle() }
        }
    }

    func prepare(_ choice: MicrophoneChoice) {
        queue.async { [self] in
            self.choice = choice
            prepareIfIdle()
        }
    }

    func start(from choice: MicrophoneChoice, generation: Int, failed: @escaping @Sendable (any Error) -> Void,
               selected: @escaping @Sendable (MicrophoneSource) -> Void) {
        queue.async { [self] in
            guard claims.withLock({ claims in
                claims.begun = generation
                return !claims.abandoned
            }) else { return }
            (self.choice, self.selected, self.failed) = (choice, selected, failed)
            do { try begin() } catch { failed(error) }
        }
    }

    /// Abandons the device whether or not its queue began, for a start that got no audio. The stop runs once the queue
    /// is free, and the sink already ignores this device's tap once the microphone adopts another.
    func abandonNow() {
        claims.withLock { $0.abandoned = true }
        queue.async { [self] in end() }
    }

    /// The name of the device the running capture records from, or nil before it runs.
    var boundName: String? { runningName.withLock { $0 } }

    /// Abandons the device when its queue has not begun `generation`. True when it did. The stop runs once the stuck
    /// call returns, so an engine that call left running stops too.
    func abandon(unlessBegun generation: Int) -> Bool {
        let abandoned = claims.withLock { claims in
            if claims.begun < generation { claims.abandoned = true }
            return claims.abandoned
        }
        if abandoned { queue.async { [self] in end() } }
        return abandoned
    }

    /// Stops recording and readies the engine for the next start, or parks it when that is Bluetooth. The same engine while
    /// it points at the same device, so a dictation costs no engine.
    func stop() {
        queue.async { [self] in
            let stopped = phase.binding?.binding
            end()
            prepareIfIdle(rearming: stopped)
        }
    }

    /// The number of engines replaced, which are all still alive. A test reads it. It never waits on the queue, which can
    /// be inside a CoreAudio call that does not return.
    var enginesKept: Int { retiredCount.load(ordering: .relaxed) }

    private func observe(_ engine: AVAudioEngine) {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                                          queue: nil) { [weak self] _ in
            guard let self else { return }
            queue.async { self.configurationChanged() }
        }
    }

    /// Reads the devices again, so one plugged in or out since is seen.
    private func begin() throws {
        let inputs = AudioDevices.inputs()
        let source = choice.map { AudioDevices.source(for: $0, among: inputs) } ?? .systemDefault
        selected?(source)
        let target = AudioDevices.input(for: source, among: inputs)
        if case .ready(let binding) = phase, binding.input == target, isCurrent(binding), (try? engine.start()) != nil {
            phase = .running(binding)
            runningName.withLock { $0 = binding.input.name }
            return
        }
        if case .parked(let input) = phase, input == target, let binding = rebind(input), (try? arm(binding, start: true)) != nil {
            return
        }
        end()
        let (binding, bound) = try point(at: target, among: inputs)
        if !bound, case .device = source, let target { selected?(.fallback(missing: target.name)) }
        try arm(binding, start: true)
    }

    /// Readies an engine for the next start when nothing records, the app may record, and the choice resolves to a wired
    /// or built-in microphone. Every device change calls it again, and a ready engine that still fits is kept, and so is
    /// the engine of the capture that just ended, `stopped`, when it still fits. A Bluetooth microphone is not readied.
    /// The engine of the capture that just ended is parked for it, and a parked engine stays while the input is the same.
    /// The start checks that the engine still fits, so this reads nothing from a parked engine.
    private func prepareIfIdle(rearming stopped: Binding? = nil) {
        guard let choice, !abandoned, phase.binding?.running != true,
              AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        else { return }
        let inputs = AudioDevices.inputs()
        let target = AudioDevices.input(for: AudioDevices.source(for: choice, among: inputs), among: inputs)
        if case .ready(let binding) = phase, binding.input == target, isCurrent(binding) { return }
        if case .parked(let input) = phase, input == target { return }
        end()
        guard let target else { return }
        if target.kind == .bluetooth {
            if let stopped, stopped.input == target { phase = .parked(target) }
            return
        }
        if let stopped, stopped.input == target, let binding = rebind(target), (try? arm(binding, start: false)) != nil { return }
        guard case let (binding, bound)? = try? point(at: target, among: inputs), bound else { return }
        try? arm(binding, start: false)
    }

    /// A fresh engine pointed at `target`, or left on the system default when CoreAudio refuses it. True when it points at
    /// `target`.
    private func point(at target: AudioDevices.Input?, among inputs: [AudioDevices.Input]) throws -> (Binding, Bool) {
        replaceEngine()
        let bound = target.map { AudioDevices.select($0.deviceID, for: engine) } ?? false
        if bound { settleAfterPicking() }
        observe(engine)
        let device = bound ? target : AudioDevices.current(of: engine).flatMap { id in inputs.first { $0.deviceID == id } }
        // The hardware format, because a chosen device leaves the node's output format at the rate of the device the
        // engine opened with, and a tap in that format fails to start. SampleSink converts from each buffer's format.
        let format = engine.inputNode.inputFormat(forBus: 0)
        guard let device, format.sampleRate > 0, format.channelCount > 0 else { throw DictationError("No microphone is available.") }
        return (Binding(input: device, format: format), bound)
    }

    /// Installs the tap and prepares the engine, then starts it or leaves it ready.
    private func arm(_ binding: Binding, start: Bool) throws {
        let input = engine.inputNode
        try input.installTapOrThrow(bufferSize: 1024, format: binding.format, block: sink.tapBlock(owner: token))
        attachVoice(to: engine, format: binding.format)
        guard LSCatchException({ self.engine.prepare() }) == nil else {
            input.removeTap(onBus: 0)
            throw DictationError("The microphone changed while preparing. Dictate again.")
        }
        if start {
            do { try engine.start() } catch {
                input.removeTap(onBus: 0)
                throw error
            }
        }
        phase = start ? .running(binding) : .ready(binding)
        if start { runningName.withLock { $0 = binding.input.name } }
    }

    /// Connects a sink node to the input, which the engine calls for every hardware buffer, about every 10 ms, where the
    /// tap gets about 100 ms at a time. The bar's waves read the voice from it. When the engine refuses the connection,
    /// the tap feeds them instead, ten times a second.
    private func attachVoice(to engine: AVAudioEngine, format: AVAudioFormat) {
        if let old = voiceNode, old.engine === engine { engine.detach(old) }
        let node = sink.voice.makeSinkNode()
        engine.attach(node)
        if LSCatchException({ engine.connect(engine.inputNode, to: node, format: format) }) == nil {
            voiceNode = node
            sink.voice.useSink(at: format.sampleRate)
        } else {
            engine.detach(node)
            voiceNode = nil
            sink.voice.useSink(at: nil)
        }
    }

    /// An engine, stopped or not, still gets property callbacks from its I/O unit on AVFAudio's own queue, and a callback
    /// that reaches the engine after it is freed crashes the app. Waiting a few seconds before freeing did not stop it.
    /// So an engine is never freed: a replaced one is kept, at about 19 KB.
    /// Only the first start or a change of device replaces one, never an ordinary stop or start or a rate change.
    private func replaceEngine() {
        retired.append(engine)
        retiredCount.store(retired.count, ordering: .relaxed)
        engine = AVAudioEngine()
    }

    /// The engine still points at the binding's device, in the format its tap takes.
    private func isCurrent(_ binding: Binding) -> Bool {
        AudioDevices.current(of: engine) == binding.input.deviceID && engine.inputNode.inputFormat(forBus: 0) == binding.format
    }

    /// `input` with the format the engine reads now, when the engine still points at it. A stopped engine can arm again in
    /// the format its input reports after the device changed rate, which a Bluetooth headset does between a call and
    /// playback quality, where a tap in the old format raises. So a rate change needs no new engine.
    private func rebind(_ input: AudioDevices.Input) -> Binding? {
        guard AudioDevices.current(of: engine) == input.deviceID else { return nil }
        let format = engine.inputNode.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { return nil }
        return Binding(input: input, format: format)
    }

    /// The longest a start waits for the change that picking a device posts.
    private static let settleLimit = 0.15

    /// Pointing a fresh engine at a device whose rate differs from the one it opened with posts a configuration change
    /// once the engine is prepared, and that change stops a started engine. Waiting for it here lets the engine start
    /// once. Restarting after it instead lost the first ~0.14 s after key-down. Any later change still restarts.
    private func settleAfterPicking() {
        let input = engine.inputNode
        guard input.inputFormat(forBus: 0).sampleRate != input.outputFormat(forBus: 0).sampleRate else { return }
        let changed = DispatchSemaphore(value: 0)
        let observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                                              queue: nil) { _ in changed.signal() }
        if LSCatchException({ self.engine.prepare() }) == nil {
            _ = changed.wait(timeout: .now() + Self.settleLimit)
        }
        NotificationCenter.default.removeObserver(observer)
    }

    /// Stops the engine, ready or running, and removes its tap. A parked engine is already stopped, and this unparks it.
    private func end() {
        if phase.binding != nil {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        phase = .idle
        runningName.withLock { $0 = nil }
    }

    /// A configuration change stops the engine, and a headset connecting posts one even to an engine on another device.
    /// A capture restarts on the device it started on and keeps appending to the same samples. It moves only when that
    /// device is gone. If the restart fails, on the same device or the one it moves to, the capture ends through `failed`
    /// rather than recording from another device or going quiet unseen. A change that leaves the engine on its device,
    /// such as a rate change, or the one picking a device posts when it comes after `settleAfterPicking` gave up, rearms
    /// the same engine in the format it reads now. A fresh engine would select the device again, post another change,
    /// and never settle.
    private func configurationChanged() {
        guard case let (binding, running)? = phase.binding else { return }
        guard !abandoned else { return end() }
        let current = rebind(binding.input)
        end()
        if let current, (try? arm(current, start: running)) != nil { return }
        guard running else { return prepareIfIdle() }
        let inputs = AudioDevices.inputs()
        do {
            if let same = inputs.first(where: { $0.uid == binding.input.uid }) {
                let (moved, bound) = try point(at: same, among: inputs)
                guard bound else { throw DictationError("Could not reopen \(same.name). Dictate again.") }
                try arm(moved, start: true)
            } else {
                try begin()
            }
        } catch {
            failed?(error)
        }
    }
}

extension AVAudioNode {
    /// AVAudioEngine raises an Objective-C exception when the tap's format no longer matches the hardware. A Bluetooth
    /// headset switching its microphone between 48 and 24 kHz does that between reading the format and this call.
    func installTapOrThrow(bufferSize: AVAudioFrameCount, format: AVAudioFormat?, block: @escaping AVAudioNodeTapBlock) throws {
        guard LSCatchException({ installTap(onBus: 0, bufferSize: bufferSize, format: format, block: block) }) == nil else {
            throw DictationError("The microphone changed while starting. Dictate again.")
        }
    }
}

/// The one piece of state shared across threads. The audio thread converts and appends, main takes, and the
/// engine's worker reads the capture in progress.
final class SampleSink: LiveAudio {
    private struct State {
        var open = false
        var converter: SampleConverter?
        var samples: [Float] = []
        var firstAudio: Instant?
        /// When the newest buffer appended ends, so a key-up can wait for the audio recorded up to it.
        var audioEnd: Instant?
    }

    private let state = Mutex(State())
    /// The device whose tap may append. A replaced device's tap, which can run on after its stuck start returns, is ignored.
    private let owner = Atomic<Int>(0)
    /// Measured outside the lock, on the audio thread, in hops far shorter than the tap's chunks.
    let voice = VoiceTap(chunkLatency: 0.13)

    var firstAudio: Instant? { state.withLock { $0.firstAudio } }

    var audioEnd: Instant? { state.withLock { $0.audioEnd } }

    /// From now on only the tap formed for `token` appends and feeds the voice.
    func adopt(_ token: Int) { owner.store(token, ordering: .sequentiallyConsistent) }

    var count: Int { state.withLock { $0.samples.count } }

    func samples(_ range: Range<Int>) -> [Float] {
        state.withLock { Array($0.samples[range.clamped(to: 0..<$0.samples.count)]) }
    }

    func open() { state.withLock { $0 = State(open: true) } }

    /// Returns the samples so far and keeps recording, starting again from none.
    func take() -> [Float] {
        state.withLock { state in
            defer { state.samples = [] }
            return state.samples
        }
    }

    /// Returns the samples, and when the last of them ended, and drops anything that arrives afterward.
    func close() -> (samples: [Float], audioEnd: Instant?) {
        state.withLock { state in
            defer { state = State() }
            return (state.samples, state.audioEnd)
        }
    }

    /// Formed here rather than in Microphone, because a closure formed inside a @MainActor method is inferred
    /// main-actor and traps when the audio thread calls it.
    func tapBlock(owner token: Int) -> AVAudioNodeTapBlock {
        { [self] buffer, when in
            guard owner.load(ordering: .sequentiallyConsistent) == token else { return }
            voice.tap(buffer, at: when)
            append(buffer, at: when, token: token)
        }
    }

    private func append(_ buffer: AVAudioPCMBuffer, at when: AVAudioTime, token: Int) {
        state.withLock { state in
            guard state.open, owner.load(ordering: .sequentiallyConsistent) == token else { return }
            if state.converter?.inputFormat != buffer.format {
                state.converter = try? SampleConverter(from: buffer.format)
            }
            guard let chunk = try? state.converter?.convert(buffer), !chunk.isEmpty else { return }
            let rate = buffer.format.sampleRate
            let duration = rate > 0 ? Double(buffer.frameLength) / rate : 0
            // Without a host time the buffer is taken to have just ended.
            let start = when.isHostTimeValid ? Instant(seconds: AVAudioTime.seconds(forHostTime: when.hostTime)) : Instant.now + -duration
            if state.firstAudio == nil { state.firstAudio = start }
            state.audioEnd = start + duration
            state.samples += chunk
        }
    }
}
