import Foundation

struct BoundedUndoHistory {
    let byteLimit: Int
    let countLimit: Int
    private(set) var snapshots: [Data] = []
    var bytes: Int { snapshots.reduce(0) { $0 + $1.count } }
    var isEmpty: Bool { snapshots.isEmpty }
    mutating func removeAll() { snapshots.removeAll() }
    mutating func removeLast() { if !snapshots.isEmpty { snapshots.removeLast() } }
    mutating func popLast() -> Data? { snapshots.popLast() }
    @discardableResult mutating func append(_ data: Data) -> Bool {
        guard data.count <= byteLimit, countLimit > 0 else { removeAll(); return false }
        while !snapshots.isEmpty && (snapshots.count >= countLimit || bytes + data.count > byteLimit) { snapshots.removeFirst() }
        snapshots.append(data)
        return true
    }
}
