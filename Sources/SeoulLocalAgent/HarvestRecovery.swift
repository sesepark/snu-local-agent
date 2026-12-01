import Foundation
import CryptoKit

/// Collectors describe their writes; the pipeline commits them only after the
/// briefing is durable. Replaying a run is safe because item IDs are stable.
struct HarvestWrite: Codable, Sendable {
    var destination: URL
    var data: Data
    var keepsPrevious: Bool? = nil
    func commit() throws { try LocalFileStorage.write(data, to: destination, keepsPrevious: keepsPrevious ?? true) }
}

struct BriefingAnalysisCache: Codable, Sendable {
    var context: String
    var items: [ClassifiedItem]

    static func context(preferences: BriefingPreferences, corrections: String, day: String) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = try encoder.encode(preferences)
        data.append(Data(("analysis-v1|" + AppConfig.model + "|" + day + "|" + corrections).utf8))
        if let prompt = Bundle.module.url(forResource: "classifier-system-prompt", withExtension: "txt") {
            data.append(try Data(contentsOf: prompt))
        }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

struct BriefingHarvestRecord: Codable, Sendable {
    var checkpointKey: String
    var sourceName: String
    var items: [SourceItem]
    var warnings: [String] = []
    var errorMessage: String?
    var writes: [HarvestWrite] = []
    var checkpoints: [String: Date]? = nil
    var analysis: BriefingAnalysisCache? = nil
    var isComplete: Bool { errorMessage == nil && warnings.isEmpty }
}

struct HarvestRecoveryStore {
    let url: URL
    init(directory: URL? = nil) {
        let root = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "SeoulLocalAgent")
        url = root.appending(path: "pending-harvest.json")
    }
    func load() throws -> [BriefingHarvestRecord] {
        let result = LocalFileStorage.loadJSON([BriefingHarvestRecord].self, from: url)
        if let issue = result.issue { throw AgentError.processFailed(issue) }
        return result.value(or: [])
    }
    func save(_ records: [BriefingHarvestRecord]) throws {
        try LocalFileStorage.validateExisting([BriefingHarvestRecord].self, at: url)
        try LocalFileStorage.writeJSON(records, to: url, keepsPrevious: false)
    }
    static func merging(previous: [BriefingHarvestRecord], fresh: [BriefingHarvestRecord]) -> [BriefingHarvestRecord] {
        var records = previous
        for current in fresh {
            if let index = records.firstIndex(where: { $0.checkpointKey == current.checkpointKey }) {
                let old = records[index]
                var merged = current
                // New evidence wins; missing sources still retain their pending work.
                merged.items = SourceDeduplicator.unique(current.items + old.items)
                if merged.analysis == nil { merged.analysis = old.analysis }
                if current.writes.isEmpty { merged.writes = old.writes }
                records[index] = merged
            } else { records.append(current) }
        }
        return records
    }
}
