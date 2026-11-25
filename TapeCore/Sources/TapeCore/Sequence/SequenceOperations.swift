import Foundation

/// Edits of a sequence's list. Each works on `items`, so side breaks stay where they are while tracks move past them.
public enum SequenceOperations {
    /// Inserts `entries` before item `index` (at the end for nil or past the end).
    public static func insert(_ sequence: inout TapeSequence, _ entries: [SequenceEntry], at index: Int?) {
        let i = min(max(index ?? sequence.items.count, 0), sequence.items.count)
        sequence.items.insert(contentsOf: entries.map(SequenceItem.track), at: i)
    }

    /// Moves the items `ids` as one block, in their order, to before item `index` as counted before the move.
    public static func move(_ sequence: inout TapeSequence, ids: Set<UUID>, to index: Int) {
        let moving = sequence.items.filter { ids.contains($0.id) }
        guard !moving.isEmpty else { return }
        let target = min(max(index, 0), sequence.items.count)
        let before = sequence.items[..<target].filter { !ids.contains($0.id) }.count
        var rest = sequence.items.filter { !ids.contains($0.id) }
        rest.insert(contentsOf: moving, at: before)
        sequence.items = rest
    }

    /// Moves each of `ids` one row up (`delta` -1) or down (+1), past a side break as past a track. A block that
    /// already touches the top or bottom stays.
    public static func move(_ sequence: inout TapeSequence, ids: Set<UUID>, by delta: Int) {
        var items = sequence.items
        let order = delta < 0 ? Array(items.indices) : Array(items.indices.reversed())
        for i in order where ids.contains(items[i].id) {
            let j = i + (delta < 0 ? -1 : 1)
            guard items.indices.contains(j), !ids.contains(items[j].id) else { continue }
            items.swapAt(i, j)
        }
        sequence.items = items
    }

    public static func remove(_ sequence: inout TapeSequence, ids: Set<UUID>) {
        sequence.items.removeAll { ids.contains($0.id) }
    }
}
