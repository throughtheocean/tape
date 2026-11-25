import Foundation

/// Single producer, single consumer ring of fixed size audio chunks. Each chunk carries
/// the generation it was rendered for and the timeline position it starts at, so the
/// consumer can drop stale audio after a seek without any lock.
///
/// Every slot has room for `laneCount` renders of the same timeline span (version compare plays one of them);
/// normal playback fills lane 0 only.
final class ChunkRing: @unchecked Sendable {
    struct Header {
        var generation: Int64 = -1
        /// Timeline frame of the first output frame.
        var startPosition: Int64 = 0
        /// Signed timeline frames advanced per output frame.
        var speed: Int64 = 1
        var frames: Int64 = 0
        /// Lanes filled in this slot, at least 1.
        var lanes: Int64 = 1
    }

    let slotCount: Int
    let chunkFrames: Int
    let channelCount: Int
    let laneCount: Int
    let headers: UnsafeMutablePointer<Header>
    let data: UnsafeMutablePointer<Float>
    /// Per slot and lane: `MeterQueue.stride` peaks (tracks, then master channels) of the audio in that lane.
    let meters: UnsafeMutablePointer<Float>
    /// Monotonic counters; slot = index % slotCount.
    let writeIndex = AtomicInt64(0)
    let readIndex = AtomicInt64(0)

    init(slotCount: Int, chunkFrames: Int, channelCount: Int, laneCount: Int = 1) {
        self.slotCount = slotCount
        self.chunkFrames = chunkFrames
        self.channelCount = channelCount
        self.laneCount = max(1, laneCount)
        headers = .allocate(capacity: slotCount)
        headers.initialize(repeating: Header(), count: slotCount)
        let samples = slotCount * self.laneCount * channelCount * chunkFrames
        data = .allocate(capacity: samples)
        data.initialize(repeating: 0, count: samples)
        meters = .allocate(capacity: slotCount * self.laneCount * MeterQueue.stride)
        meters.initialize(repeating: 0, count: slotCount * self.laneCount * MeterQueue.stride)
    }

    deinit {
        headers.deallocate()
        data.deallocate()
        meters.deallocate()
    }

    var filled: Int { Int(writeIndex.load() - readIndex.load()) }

    @inline(__always)
    func channel(slot: Int, lane: Int = 0, channel: Int) -> UnsafeMutablePointer<Float> {
        data + ((slot * laneCount + lane) * channelCount + channel) * chunkFrames
    }

    @inline(__always)
    func meters(slot: Int, lane: Int = 0) -> UnsafeMutablePointer<Float> {
        meters + (slot * laneCount + lane) * MeterQueue.stride
    }
}
