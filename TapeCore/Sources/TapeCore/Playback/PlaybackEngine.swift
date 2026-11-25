import Accelerate
import AVFoundation
import Foundation

/// Plays the edit list through `AVAudioEngine`.
///
/// A producer thread renders through `EditListRenderer` into a `ChunkRing` a few tens of
/// milliseconds ahead; the `AVAudioSourceNode` render block only copies from the ring, so the
/// realtime thread never reads files or takes locks. Shuttle speeds and reverse are rendered
/// by the producer in blocks.
public final class PlaybackEngine: @unchecked Sendable {
    public static let chunkFrames = 512
    static let slotCount = 16
    static let targetFill = 6
    /// Versions a compare plays side by side.
    public static let maxCompareLanes = 4
    /// Length of the crossfade when the compare switches versions.
    public static let compareCrossfadeSeconds = 0.01
    /// Fade out of the old position and fade in of the new one when `play(declick:)` jumps while playing.
    public static let declickSeconds = 0.005

    public private(set) var sessionRate: Double = 48000
    public private(set) var channelCount: Int = 2
    public private(set) var isPlaying = false
    public private(set) var speed = 1

    /// Track and master peaks of the audio as it is played.
    public let meters = MeterQueue()
    /// Render callbacks that ran short while audio was flowing in the same play generation.
    public let underruns = AtomicInt64(0)

    private let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private var ring: ChunkRing?
    private var producer: Thread?

    private struct Command {
        var generation: Int64 = 0
        var start: Int64 = 0
        var speed: Int64 = 1
        var playing = false
    }

    private let lock = NSLock()
    private var command = Command()
    private var editList = EditList.empty
    private var loopRange: SampleRange?
    private let wake = DispatchSemaphore(value: 0)
    private var stopProducer = AtomicInt64(0)

    // Shared with the render block.
    private let generation = AtomicInt64(0)
    /// Timeline position of the first frame of the last rendered buffer.
    private let bufferPosition = AtomicInt64(0)
    private let bufferHostTime = AtomicInt64(0)
    private let bufferFrames = AtomicInt64(0)
    private let bufferSpeed = AtomicInt64(1)
    private let firstAudioHostTime = AtomicInt64(0)
    /// The compare lane the render callback plays; it crossfades to a new one within one callback.
    private let compareLaneIndex = AtomicInt64(0)
    /// The generation that starts with a fade out of the old one and a fade in, or -1.
    private let declickGeneration = AtomicInt64(-1)
    private var playRequestHostTime: UInt64 = 0
    private var pausedPosition: Int64 = 0
    private var configObserver: NSObjectProtocol?

    /// Milliseconds from the last `play` call until its first frame reached the output, plus output latency.
    public private(set) var lastStartLatencyMs: Double?

    public init() {
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            self?.restartAfterConfigurationChange()
        }
    }

    deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        shutdown()
    }

    // MARK: Setup

    /// Offline manual rendering instead of the output device; used by tests.
    public private(set) var isManual = false

    public func configure(sessionRate: Double, channelCount: Int, manualRendering: Bool = false) throws {
        if sourceNode != nil, sessionRate == self.sessionRate, channelCount == self.channelCount, manualRendering == isManual { return }
        shutdown()
        self.sessionRate = sessionRate
        self.channelCount = max(1, channelCount)
        let ring = ChunkRing(slotCount: Self.slotCount, chunkFrames: Self.chunkFrames, channelCount: self.channelCount,
                             laneCount: Self.maxCompareLanes)
        self.ring = ring
        let format = AVAudioFormat.deinterleavedFloat(sampleRate: sessionRate, channels: self.channelCount)
        let node = makeSourceNode(format: format, ring: ring)
        sourceNode = node
        isManual = manualRendering
        if manualRendering {
            if engine.isInManualRenderingMode { engine.disableManualRenderingMode() }
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.prepare()
        try engine.start()

        stopProducer = AtomicInt64(0)
        let stopFlag = stopProducer
        let thread = Thread { [weak self] in
            self?.producerLoop(ring: ring, stop: stopFlag)
        }
        thread.qualityOfService = .userInteractive
        thread.name = "tape.playback.producer"
        producer = thread
        thread.start()
    }

    /// Pulls `frames` of transport output in manual rendering mode. Waits for the producer
    /// before each block so the result does not depend on thread timing.
    public func renderManual(frames: Int) throws -> [[Float]] {
        let buffer = makeManualBuffer()
        var out = [[Float]](repeating: [], count: channelCount)
        var done = 0
        while done < frames {
            let n = min(Self.manualBlock, frames - done)
            try renderManual(frames: n, into: buffer)
            for c in 0..<channelCount {
                out[c].append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![c], count: Int(buffer.frameLength)))
            }
            done += n
        }
        return out
    }

    /// Largest block `renderManual(frames:into:)` takes.
    public static let manualBlock = 512

    /// A buffer in the manual rendering format, `manualBlock` frames.
    public func makeManualBuffer() -> AVAudioPCMBuffer {
        AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: AVAudioFrameCount(Self.manualBlock))!
    }

    /// Pulls one block (at most `manualBlock` frames) of transport output into `buffer`.
    public func renderManual(frames n: Int, into buffer: AVAudioPCMBuffer) throws {
        precondition(isManual, "configure with manualRendering first")
        waitForProducer(frames: n)
        let status = try engine.renderOffline(AVAudioFrameCount(n), to: buffer)
        guard status == .success else { throw TapeError.failed("Manual render status \(status.rawValue)") }
        // Offline, the ring drains as fast as this is called; without a wake the producer refills every 2 ms.
        wake.signal()
    }

    private func waitForProducer(frames: Int) {
        guard let ring, isPlaying else { return }
        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline {
            let r = ring.readIndex.load(), w = ring.writeIndex.load()
            var available = 0
            var i = r
            while i < w {
                let h = ring.headers[Int(i % Int64(ring.slotCount))]
                if h.generation == generation.load() { available += Int(h.frames) }
                i += 1
            }
            if available >= frames + ring.chunkFrames || ring.slotCount - Int(w - r) <= 1 { return }
            if lock.withLock({ producerEnded }) { return }
            usleep(200)
        }
    }

    /// Set by the producer when the current generation reached the end without a loop.
    private var producerEnded = false

    /// Output gain after the edit list, 0 to 1.
    public var outputVolume: Float {
        get { engine.mainMixerNode.outputVolume }
        set { engine.mainMixerNode.outputVolume = newValue }
    }

    public func shutdown() {
        stopProducer.store(1)
        wake.signal()
        producer = nil
        if engine.isRunning { engine.stop() }
        if let node = sourceNode {
            engine.detach(node)
            sourceNode = nil
        }
        isPlaying = false
    }

    private func restartAfterConfigurationChange() {
        guard sourceNode != nil, !engine.isRunning else { return }
        engine.prepare()
        try? engine.start()
    }

    // MARK: Transport

    /// The list playback renders now (a preview's while one runs).
    public var currentEditList: EditList { lock.withLock { editList } }

    public func setEditList(_ list: EditList) {
        lock.withLock { editList = list }
        wake.signal()
    }

    /// Which of the edit list's `compareTracks` is heard. Takes effect at the next render callback, with a
    /// `compareCrossfadeSeconds` crossfade while playing, since every version is already rendered.
    public var compareLane: Int {
        get { Int(compareLaneIndex.load()) }
        set { compareLaneIndex.store(Int64(min(max(newValue, 0), Self.maxCompareLanes - 1))) }
    }

    /// Range playback loops over, or nil for no loop.
    public func setLoop(_ range: SampleRange?) {
        lock.withLock { loopRange = range }
    }

    /// Starts playing at `position`. With `declick` and playback already running (a locate, a scrub, a speed change),
    /// what was playing fades out over `declickSeconds` and the new position fades in, instead of a hard cut.
    public func play(from position: Int64, speed: Int = 1, declick: Bool = false) {
        let s = speed == 0 ? 1 : speed
        playRequestHostTime = mach_absolute_time()
        firstAudioHostTime.store(0)
        lastStartLatencyMs = nil
        let wasPlaying = isPlaying
        lock.withLock {
            command.generation += 1
            command.start = position
            command.speed = Int64(s)
            command.playing = true
            producerEnded = false
            declickGeneration.store(declick && wasPlaying ? command.generation : -1)
            publishGeneration(command.generation)
        }
        bufferPosition.store(position)
        bufferFrames.store(0)
        bufferSpeed.store(Int64(s))
        isPlaying = true
        self.speed = s
        wake.signal()
    }

    public func pause() {
        let p = position
        lock.withLock {
            command.generation += 1
            command.playing = false
            publishGeneration(command.generation)
        }
        pausedPosition = p
        isPlaying = false
    }

    /// Moves the stopped transport.
    public func locate(_ position: Int64) {
        if isPlaying {
            play(from: position, speed: speed)
        } else {
            pausedPosition = position
        }
    }

    private func publishGeneration(_ g: Int64) { generation.store(g) }

    /// Audible position, extrapolated from the last render callback at display rate.
    public var position: Int64 {
        guard isPlaying else { return pausedPosition }
        let host = bufferHostTime.load()
        let start = bufferPosition.load()
        let frames = bufferFrames.load()
        let spd = bufferSpeed.load()
        guard host != 0 else { return start }
        let now = mach_absolute_time()
        let elapsed = now > UInt64(host) ? Self.seconds(now - UInt64(host)) : 0
        let advanced = min(Int64(elapsed * sessionRate), frames)
        return start + advanced * spd
    }

    /// The last buffer handed to the output: its first timeline frame and host time. Nil while stopped or before
    /// the first buffer of a play.
    public var renderAnchor: Overdub.RenderAnchor? {
        guard isPlaying else { return nil }
        for _ in 0..<4 {
            let host = bufferHostTime.load()
            let position = bufferPosition.load(), speed = bufferSpeed.load()
            guard host != 0, bufferFrames.load() > 0 else { return nil }
            if bufferHostTime.load() == host {
                return Overdub.RenderAnchor(position: position, hostSeconds: Double.hostSeconds(UInt64(host)), speed: speed)
            }
        }
        return nil
    }

    /// Milliseconds from the last `play` call until its first frame was handed to the output unit.
    public private(set) var lastEngineLatencyMs: Double?

    /// Latency the output device and driver add after the engine, in milliseconds.
    public var outputLatencyMs: Double { engine.outputNode.presentationLatency * 1000 }

    public func updateStartLatency() {
        guard lastStartLatencyMs == nil else { return }
        let first = firstAudioHostTime.load()
        guard first != 0, UInt64(first) > playRequestHostTime else { return }
        let engineMs = Self.seconds(UInt64(first) - playRequestHostTime) * 1000
        lastEngineLatencyMs = engineMs
        lastStartLatencyMs = engineMs + outputLatencyMs
    }

    static func seconds(_ hostTicks: UInt64) -> Double {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(hostTicks) * Double(info.numer) / Double(info.denom) / 1e9
    }

    // MARK: Render thread

    private func makeSourceNode(format: AVAudioFormat, ring: ChunkRing) -> AVAudioSourceNode {
        let generation = self.generation
        let bufferPosition = self.bufferPosition
        let bufferHostTime = self.bufferHostTime
        let bufferFrames = self.bufferFrames
        let bufferSpeed = self.bufferSpeed
        let firstAudio = self.firstAudioHostTime
        let consumerOffset = AtomicInt64(0)
        let channels = ring.channelCount
        let meters = self.meters
        let underruns = self.underruns
        let lastGeneration = AtomicInt64(-1)
        let lastFull = AtomicInt64(0)
        // Compare lanes: the one playing, the one fading out, and the frames of crossfade left.
        let compareTarget = self.compareLaneIndex
        let laneNow = AtomicInt64(0)
        let laneFrom = AtomicInt64(0)
        let fadeLeft = AtomicInt64(0)
        let fadeFrames = max(1, Int(sessionRate * Self.compareCrossfadeSeconds))
        let declickGeneration = self.declickGeneration
        let declickFrames = max(1, Int(sessionRate * Self.declickSeconds))
        let fadeInLeft = AtomicInt64(0)

        return AVAudioSourceNode(format: format) { _, timestamp, frameCount, ablPointer -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(ablPointer)
            let total = Int(frameCount)
            let gen = generation.load()
            var out = 0
            var offset = consumerOffset.load()
            var firstPosition: Int64 = .min
            var lastSpeed: Int64 = 1
            let target = Int(compareTarget.load())
            var current = Int(laneNow.load()), from = Int(laneFrom.load()), fade = Int(fadeLeft.load())
            var fadeIn = Int(fadeInLeft.load())
            let previous = lastGeneration.load()
            if gen != previous {
                let staleLane = current
                current = target
                fade = 0
                fadeIn = 0
                if declickGeneration.load() == gen {
                    // The audio the old position had queued fades out within this callback, the new one fades in.
                    let length = min(declickFrames, total)
                    var r = ring.readIndex.load()
                    var o = Int(offset)
                    while out < length, r < ring.writeIndex.load() {
                        let slot = Int(r % Int64(ring.slotCount))
                        let header = ring.headers[slot]
                        guard header.generation == previous else { break }
                        let lane = min(staleLane, Int(max(1, header.lanes)) - 1)
                        let n = min(Int(header.frames) - o, length - out)
                        for c in 0..<min(channels, abl.count) {
                            guard let dst = abl[c].mData?.assumingMemoryBound(to: Float.self) else { continue }
                            let src = ring.channel(slot: slot, lane: lane, channel: c) + o
                            for k in 0..<n { dst[out + k] = src[k] * Float(length - out - k - 1) / Float(length) }
                        }
                        out += n
                        o += n
                        if o >= Int(header.frames) {
                            r += 1
                            o = 0
                        }
                    }
                    ring.readIndex.store(r)
                    offset = Int64(o)
                    fadeIn = declickFrames
                }
            }
            while out < total {
                let r = ring.readIndex.load()
                if r == ring.writeIndex.load() { break }
                let slot = Int(r % Int64(ring.slotCount))
                let header = ring.headers[slot]
                if header.generation != gen {
                    ring.readIndex.store(r + 1)
                    offset = 0
                    continue
                }
                let lanes = Int(max(1, header.lanes))
                if target != current, fade == 0 {
                    from = current
                    current = target
                    fade = fadeFrames
                }
                let cur = min(current, lanes - 1), old = min(from, lanes - 1)
                if offset == 0 { meters.push(ring.meters(slot: slot, lane: cur)) }
                if firstPosition == .min { firstPosition = header.startPosition + (offset - Int64(out)) * header.speed }
                lastSpeed = header.speed
                let n = min(Int(header.frames - offset), total - out)
                let ramp = fade > 0 && old != cur ? min(n, fade) : 0
                for c in 0..<min(channels, abl.count) {
                    guard let dst = abl[c].mData?.assumingMemoryBound(to: Float.self) else { continue }
                    let b = ring.channel(slot: slot, lane: cur, channel: c) + Int(offset)
                    if ramp > 0 {
                        let a = ring.channel(slot: slot, lane: old, channel: c) + Int(offset)
                        for k in 0..<ramp {
                            let g = Float(fadeFrames - fade + k + 1) / Float(fadeFrames)
                            dst[out + k] = a[k] + (b[k] - a[k]) * g
                        }
                    }
                    (dst + out + ramp).update(from: b + ramp, count: n - ramp)
                    for k in 0..<min(n, fadeIn) { dst[out + k] *= Float(declickFrames - fadeIn + k + 1) / Float(declickFrames) }
                }
                fade = ramp > 0 ? fade - ramp : 0
                fadeIn -= min(n, fadeIn)
                out += n
                offset += Int64(n)
                if offset >= header.frames {
                    ring.readIndex.store(r + 1)
                    offset = 0
                }
            }
            consumerOffset.store(offset)
            laneNow.store(Int64(current))
            laneFrom.store(Int64(from))
            fadeLeft.store(Int64(fade))
            fadeInLeft.store(Int64(fadeIn))
            if out < total, lastFull.load() == 1, lastGeneration.load() == gen { _ = underruns.add(1) }
            lastFull.store(out == total ? 1 : 0)
            lastGeneration.store(gen)
            if out < total {
                for c in 0..<abl.count {
                    guard let dst = abl[c].mData?.assumingMemoryBound(to: Float.self) else { continue }
                    (dst + out).update(repeating: 0, count: total - out)
                }
            }
            if out > 0, firstPosition != .min {
                bufferPosition.store(firstPosition)
                bufferFrames.store(Int64(out))
                bufferSpeed.store(lastSpeed)
                let host = timestamp.pointee.mFlags.contains(.hostTimeValid) ? timestamp.pointee.mHostTime : mach_absolute_time()
                bufferHostTime.store(Int64(host))
                if firstAudio.load() == 0 { firstAudio.store(Int64(mach_absolute_time())) }
            }
            return noErr
        }
    }

    // MARK: Producer thread

    private func producerLoop(ring: ChunkRing, stop: AtomicInt64) {
        let renderer = EditListRenderer(maxFrames: 8192)
        renderer.metering = true
        let maxSpeed = 8
        let work = SampleBuffer(channelCount: ring.channelCount, capacity: ring.chunkFrames * maxSpeed)
        // K-weighting of what is played, per channel, for the loudness meter.
        let kSetup = vDSP_biquad_CreateSetup(Loudness.kWeighting(sampleRate: sessionRate), 2)
        defer { if let kSetup { vDSP_biquad_DestroySetup(kSetup) } }
        let freshDelays = [[Float]](repeating: [Float](repeating: 0, count: 6), count: ring.channelCount)
        var kDelays = [[[Float]]](repeating: freshDelays, count: ring.laneCount)
        let kWeights = Loudness.weights(channelCount: ring.channelCount).map(Float.init)
        var kOut = [Float](repeating: 0, count: ring.chunkFrames)
        var myGeneration: Int64 = -1
        var genStartIndex: Int64 = 0
        var pos: Int64 = 0
        var speed: Int64 = 1
        var ended = false

        while stop.load() == 0 {
            lock.lock()
            let cmd = command
            let list = editList
            let loop = loopRange
            if cmd.generation != myGeneration { producerEnded = false }
            lock.unlock()

            if cmd.generation != myGeneration {
                myGeneration = cmd.generation
                genStartIndex = ring.writeIndex.load()
                pos = cmd.start
                speed = cmd.speed
                ended = false
                for l in kDelays.indices { kDelays[l] = freshDelays }
            }
            if !cmd.playing || ended {
                _ = wake.wait(timeout: .now() + .milliseconds(20))
                continue
            }
            let w = ring.writeIndex.load()
            let r = ring.readIndex.load()
            let ownFill = w - max(r, genStartIndex)
            if ownFill >= Int64(Self.targetFill) || w - r >= Int64(ring.slotCount) {
                _ = wake.wait(timeout: .now() + .milliseconds(2))
                continue
            }

            let step = abs(speed)
            let length = list.length
            var outFrames = Int64(ring.chunkFrames)
            var spanStart: Int64
            var span: Int64
            if speed > 0 {
                let loopLimited = loop.map { pos < $0.end } ?? false
                let limit = loopLimited ? loop!.end : length
                span = min(outFrames * step, limit - pos)
                if span < step {
                    if loopLimited, let loop, loop.length >= step {
                        pos = loop.start
                    } else {
                        ended = true
                        lock.withLock { producerEnded = true }
                    }
                    continue
                }
                spanStart = pos
            } else {
                let loopLimited = loop.map { pos > $0.start } ?? false
                let limit = loopLimited ? loop!.start : 0
                span = min(outFrames * step, pos - limit)
                if span < step {
                    if loopLimited, let loop, loop.length >= step {
                        pos = loop.end
                    } else {
                        ended = true
                        lock.withLock { producerEnded = true }
                    }
                    continue
                }
                spanStart = pos - (span / step) * step
            }
            outFrames = span / step
            span = outFrames * step

            let slot = Int(w % Int64(ring.slotCount))
            let n = Int(outFrames)
            let filter = [Float](repeating: 1 / Float(step), count: Int(step))
            // A compare renders every version of the span, each isolated, into its own lane.
            let lanes = list.compareTracks.isEmpty ? 1 : min(list.compareTracks.count, ring.laneCount)
            for lane in 0..<lanes {
                let laneList = list.compareTracks.isEmpty ? list : list.isolating(list.compareTracks[lane])
                renderer.render(laneList, start: spanStart, frames: Int(span), into: work)
                for c in 0..<ring.channelCount {
                    let dst = ring.channel(slot: slot, lane: lane, channel: c)
                    let src = work.channels[c]
                    if step == 1 {
                        dst.update(from: src, count: n)
                    } else {
                        // Box filter decimation.
                        vDSP_desamp(src, vDSP_Stride(step), filter, dst, vDSP_Length(n), vDSP_Length(step))
                    }
                    if speed < 0 { vDSP_vrvrs(dst, 1, vDSP_Length(n)) }
                }
                let meterSlot = ring.meters(slot: slot, lane: lane)
                meterSlot.update(repeating: 0, count: MeterQueue.stride)
                for (i, peak) in renderer.trackPeaks.prefix(MeterQueue.maxTracks).enumerated() { meterSlot[i] = peak }
                for (i, peak) in renderer.masterPeaks.prefix(MeterQueue.maxMasterChannels).enumerated() {
                    meterSlot[MeterQueue.maxTracks + i] = peak
                }
                if let kSetup {
                    for c in 0..<min(ring.channelCount, MeterQueue.maxMasterChannels) {
                        var squares: Float = 0
                        vDSP_biquad(kSetup, &kDelays[lane][c], ring.channel(slot: slot, lane: lane, channel: c), 1, &kOut, 1,
                                    vDSP_Length(n))
                        vDSP_svesq(kOut, 1, &squares, vDSP_Length(n))
                        meterSlot[MeterQueue.energyIndex + c] = squares * kWeights[c]
                    }
                    meterSlot[MeterQueue.framesIndex] = Float(n)
                }
            }
            ring.headers[slot] = ChunkRing.Header(generation: myGeneration, startPosition: pos, speed: speed, frames: outFrames,
                                                  lanes: Int64(lanes))
            ring.writeIndex.store(w + 1)
            pos += speed > 0 ? span : -span
            if let loop {
                if speed > 0, pos >= loop.end, spanStart < loop.end { pos = loop.start }
                if speed < 0, pos <= loop.start, spanStart + span > loop.start { pos = loop.end }
            }
        }
    }
}
