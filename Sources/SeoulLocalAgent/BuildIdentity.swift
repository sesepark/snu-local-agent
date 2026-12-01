import Foundation

enum BuildIdentity {
    static var summary: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "개발 빌드"
        let revision = info["BuildRevision"] as? String ?? "작업 트리"
        let date = info["BuildTimestamp"] as? String ?? ""
        return ["버전 " + version, revision, date].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
