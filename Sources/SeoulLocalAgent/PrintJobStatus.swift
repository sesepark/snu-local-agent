import Foundation

/// CUPS reports processing progress, which does not prove paper has left the printer.
struct PrintJobStatus: Identifiable, Equatable, Sendable {
    enum State: String, Sendable {
        case pending, held, processing, stopped, canceled, aborted, completed, unknown
        init(ipp: String) {
            self = ["3": .pending, "4": .held, "5": .processing, "6": .stopped,
                    "7": .canceled, "8": .aborted, "9": .completed][ipp]
                ?? State(rawValue: ipp.replacingOccurrences(of: "pending-held", with: "held")
                    .replacingOccurrences(of: "processing-stopped", with: "stopped")) ?? .unknown
        }
        var isTerminal: Bool { self == .completed || self == .canceled || self == .aborted }
        var title: String {
            switch self {
            case .pending: "인쇄 대기"
            case .held: "보류됨"
            case .processing: "서버 처리 중"
            case .stopped: "작업 멈춤"
            case .canceled: "취소됨"
            case .aborted: "실패"
            case .completed: "서버 처리 완료"
            case .unknown: "상태 확인 필요"
            }
        }
    }
    let id: String
    var title = ""
    var state: State = .unknown
    var reasons = ""
    var sheets: Int?
    var sheetsCompleted: Int?
    var impressions: Int?
    var impressionsCompleted: Int?
    var createdAt: Date?

    var progress: Double? {
        if let total = sheets, total > 0, let done = sheetsCompleted {
            return min(1, max(0, Double(done) / Double(total)))
        }
        if let total = impressions, total > 0, let done = impressionsCompleted {
            return min(1, max(0, Double(done) / Double(total)))
        }
        return nil
    }
    var progressText: String {
        if let done = sheetsCompleted, (sheets ?? 0) > 0 || impressionsCompleted == nil || done > 0 {
            return sheets.map { "서버 처리 \(done) / \($0)장" } ?? "서버 처리 \(done)장 · 전체 매수 미제공"
        }
        if let done = impressionsCompleted {
            return impressions.map { "서버 처리 \(done) / \($0)면" } ?? "서버 처리 \(done)면 · 전체 면수 미제공"
        }
        return "처리 매수를 프린터가 제공하지 않습니다"
    }

    private static func tests(_ output: String) -> [[String: Any]]? {
        // ipptool appends a human-readable score after the XML when multiple tests run.
        guard let start = output.range(of: "<?xml"), let end = output.range(of: "</plist>"),
              let data = String(output[start.lowerBound..<end.upperBound]).data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let tests = plist["Tests"] as? [[String: Any]], !tests.isEmpty,
              tests.allSatisfy({ $0["Successful"] as? Bool == true }) else { return nil }
        return tests
    }
    static func isValidResponse(_ output: String) -> Bool { tests(output) != nil }

    static func parse(_ output: String, printer: String) -> [Self] {
        guard let tests = tests(output) else { return [] }
        var byID: [String: Self] = [:]
        for fields in tests.flatMap({ $0["ResponseAttributes"] as? [[String: Any]] ?? [] }) {
            guard let number = fields["job-id"] as? Int, number > 0 else { continue }
            let id = "\(printer)-\(number)"
            var job = Self(id: id)
            job.title = fields["job-name"] as? String ?? ""
            let rawState = (fields["job-state"] as? Int).map(String.init) ?? (fields["job-state"] as? String ?? "")
            job.state = State(ipp: rawState)
            job.reasons = (fields["job-state-reasons"] as? [String])?.joined(separator: ", ")
                ?? (fields["job-state-reasons"] as? String ?? "")
            job.sheets = nonnegative(fields["job-media-sheets"])
            job.sheetsCompleted = nonnegative(fields["job-media-sheets-completed"])
            job.impressions = nonnegative(fields["job-impressions"])
            job.impressionsCompleted = nonnegative(fields["job-impressions-completed"])
            if let seconds = fields["time-at-creation"] as? Int, seconds > 0 {
                job.createdAt = Date(timeIntervalSince1970: Double(seconds))
            }
            // The two Get-Jobs operations can observe the same job on either side
            // of completion. The later terminal report must win that race.
            if byID[id] == nil || (job.state.isTerminal && byID[id]?.state.isTerminal == false) {
                byID[id] = job
            }
        }
        return byID.values.sorted {
            if $0.state.isTerminal != $1.state.isTerminal { return !$0.state.isTerminal }
            return (Int($0.id.split(separator: "-").last ?? "") ?? 0) > (Int($1.id.split(separator: "-").last ?? "") ?? 0)
        }
    }
    private static func nonnegative(_ value: Any?) -> Int? {
        guard let number = value as? Int, number >= 0 else { return nil }
        return number
    }

    /// Standard read-only Get-Jobs; fetch active jobs and newest completed jobs separately.
    static let request = operation("not-completed") + "\n" + operation("completed")
    private static func operation(_ whichJobs: String) -> String {
        """
        {
          NAME "Print activity \(whichJobs)"
          OPERATION Get-Jobs
          GROUP operation-attributes-tag
          ATTR charset attributes-charset utf-8
          ATTR language attributes-natural-language en
          ATTR uri printer-uri $uri
          ATTR name requesting-user-name $user
          ATTR keyword which-jobs \(whichJobs)
          ATTR integer limit 50
          ATTR keyword requested-attributes job-id,job-name,job-state,job-state-reasons,job-media-sheets,job-media-sheets-completed,job-impressions,job-impressions-completed,time-at-creation
          STATUS successful-ok
        }
        """
    }

}

struct DuplexSheetPlan: Equatable, Sendable {
    let faces: Int
    let copies: Int
    var count: Int { PrintComposition.sheetCount(pages: faces, numberUp: 2) * max(1, copies) }
    func front(at stackIndex: Int, reverse: Bool) -> Int? {
        guard stackIndex >= 0, stackIndex < count else { return nil }
        let perCopy = PrintComposition.sheetCount(pages: faces, numberUp: 2)
        guard perCopy > 0 else { return nil }
        let index = reverse ? count - 1 - stackIndex : stackIndex
        return (index % perCopy) * 2
    }
    func back(at stackIndex: Int, reverse: Bool) -> Int? {
        guard let front = front(at: stackIndex, reverse: reverse), front + 1 < faces else { return nil }
        return front + 1
    }
}
