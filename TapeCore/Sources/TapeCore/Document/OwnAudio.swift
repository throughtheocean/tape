import Foundation

/// What a package's own `sources/` holds that closing it without saving would lose, by how each file got there.
public struct OwnAudio: Equatable, Sendable {
    /// Files the record engine wrote.
    public var recordings = 0
    /// Files that exist nowhere else but are not known recordings: no origin (an older document, or one an older
    /// build saved), a consolidated copy whose original is gone or changed, or processed audio whose root is gone.
    public var otherAudio = 0
    /// Of the counted files, those no region plays, directly or through processed audio made from them.
    public var offTimeline = 0
    /// Processed audio whose root is still there; it adds nothing to the count.
    public var processed = 0
    /// Consolidated copies whose original is still on disk as it was; they add nothing to the count.
    public var copies = 0

    /// Files that exist nowhere else.
    public var count: Int { recordings + otherAudio }

    public init(recordings: Int = 0, otherAudio: Int = 0, offTimeline: Int = 0, processed: Int = 0, copies: Int = 0) {
        self.recordings = recordings
        self.otherAudio = otherAudio
        self.offTimeline = offTimeline
        self.processed = processed
        self.copies = copies
    }

    /// Sorts `files` (names in `sources/`). `sources` are the project's sources now; `earlier` are sources it had
    /// before (undone takes and processes leave their files behind). `played` are the sources regions use.
    /// `original` tells size and date of a file outside the package (path, bookmark), nil when it is gone.
    public init(files: [String], sources: [SourceRef], earlier: [SourceRef] = [], played: Set<UUID>,
                original: (String, Data?) -> SourceRef.FileFacts?) {
        var byID: [UUID: SourceRef] = [:], byFile: [String: SourceRef] = [:]
        for ref in earlier + sources {
            byID[ref.id] = ref
            if case let .package(name) = ref.location { byFile[name] = ref }
        }
        let present = Set(files)

        // The original of a consolidated copy is there as it was copied. Copies from before size and date were
        // kept only need it to exist.
        func unchanged(_ path: String, _ bookmark: Data?, _ size: Int64?, _ modified: Date?) -> Bool {
            guard let now = original(path, bookmark) else { return false }
            if let size, size != now.size { return false }
            if let modified, abs(modified.timeIntervalSince(now.modified)) > 0.001 { return false }
            return true
        }

        // Whether the audio `id` was made from is still somewhere: on disk, or in this package.
        func rootHolds(_ id: UUID, _ seen: Set<UUID>) -> Bool {
            guard !seen.contains(id), let ref = byID[id] else { return false }
            switch ref.location {
            case let .external(path, bookmark):
                return original(path, bookmark) != nil
            case let .package(name):
                if present.contains(name) { return true }
                switch ref.origin {
                case let .consolidated(path, bookmark, size, modified)?: return unchanged(path, bookmark, size, modified)
                case let .processed(from)?: return rootHolds(from, seen.union([id]))
                default: return false
                }
            }
        }

        // A source is on the timeline when a region plays it or something processed from it.
        var live = Set<UUID>()
        for id in played {
            var next: UUID? = id
            while let id = next, !live.contains(id) {
                live.insert(id)
                if case let .processed(from)? = byID[id]?.origin { next = from } else { next = nil }
            }
        }

        for name in files {
            let ref = byFile[name]
            let counted: Bool
            switch ref?.origin {
            case .recorded?:
                recordings += 1
                counted = true
            case let .consolidated(path, bookmark, size, modified)? where unchanged(path, bookmark, size, modified):
                copies += 1
                counted = false
            case let .processed(from)? where rootHolds(from, [ref!.id]):
                processed += 1
                counted = false
            default:
                otherAudio += 1
                counted = true
            }
            if counted, !(ref.map { live.contains($0.id) } ?? false) { offTimeline += 1 }
        }
    }
}
