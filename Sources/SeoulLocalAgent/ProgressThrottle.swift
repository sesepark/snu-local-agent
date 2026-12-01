import Foundation

final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date.distantPast
    func accept(_ fraction: Double) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        guard fraction >= 1 || now.timeIntervalSince(last) >= 0.1 else { return false }
        last = now
        return true
    }
}
