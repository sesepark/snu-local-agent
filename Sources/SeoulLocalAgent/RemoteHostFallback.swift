import Foundation

/// Choose a route with read-only probes before sending a request with side effects.
enum RemoteHostFallback {
    static func ordered(_ hosts: [String], preferred: String? = nil) -> [String] {
        var seen = Set<String>()
        let hosts = hosts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        guard let preferred, hosts.contains(preferred) else { return hosts }
        return [preferred] + hosts.filter { $0 != preferred }
    }

    static func firstReachable(_ hosts: [String], probe: (String) async throws -> Void) async throws -> String {
        var lastError: Error = AgentError.processFailed("연결할 서버 주소가 없습니다.")
        for host in ordered(hosts) {
            try Task.checkCancellation()
            do {
                try await probe(host)
                return host
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                lastError = error
            }
        }
        throw lastError
    }

    static func performOnce<T>(_ hosts: [String], probe: (String) async throws -> Void,
                               perform: (String) async throws -> T) async throws -> T {
        let host = try await firstReachable(hosts, probe: probe)
        try Task.checkCancellation()
        return try await perform(host)
    }
}
