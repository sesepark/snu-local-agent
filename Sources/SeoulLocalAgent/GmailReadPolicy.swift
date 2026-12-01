import Foundation

enum GmailReadPolicy {
    enum Failure { case authentication, rateLimited, other }
    static func failure(_ message: String) -> Failure {
        let text = message.lowercased()
        if ["ratelimit", "quota exceeded"].contains(where: text.contains) || hasStatus(429, in: text) { return .rateLimited }
        if ["invalid_grant", "unauthorized", "refresh token", "oauth"].contains(where: text.contains) || hasStatus(401, in: text) { return .authentication }
        return .other
    }

    /// An HTTP status standing on its own — "Error 429:", "(429 …)" — not the same
    /// digits inside a thread ID, a byte count or a longer number. A substring test
    /// read a hex thread ID like `18f4a429c` as a rate limit, which now pauses the
    /// account's remaining bodies.
    static func hasStatus(_ code: Int, in text: String) -> Bool {
        text.range(of: "(?<![0-9a-z])\(code)(?![0-9a-z])", options: [.regularExpression, .caseInsensitive]) != nil
    }
    static func summary(_ message: String) -> String {
        switch failure(message) {
        case .authentication: "로그인이 만료되었거나 인증을 갱신하지 못했습니다. 계정을 다시 연결해 주세요."
        case .rateLimited: "Gmail 사용량 제한에 도달했습니다. 잠시 기다린 뒤 다시 시도해 주세요."
        case .other: ConnectionProbe.firstLine(of: message)
        }
    }
}

struct GmailEvidence: Codable, Sendable {
    var fetchedAt: Date? = nil
    var body: String
    var snippet: String
    var subject: String?
    var author: String?
}
struct GmailEvidenceCache: Codable {
    var entries: [String: GmailEvidence] = [:]
    static let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appending(path: "SeoulLocalAgent/gmail-evidence-cache.json")
}
