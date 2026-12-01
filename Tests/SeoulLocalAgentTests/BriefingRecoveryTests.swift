import Foundation
#if canImport(Testing)
import Testing
@testable import SeoulLocalAgent

@Suite("브리핑 요청·배치 복구")
struct BriefingRecoveryTests {
    @Test("장치 중단 전 성공 배치를 디스크에 보존하고 웹 재수집 시각이 바뀌어도 재사용한다")
    func durableBatchesSurviveDeviceStop() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let size = AppConfig.classificationBatchSize
        let start = Date()
        func items(at date: Date) -> [SourceItem] {
            (0...size).map { i in
                SourceItem(id: "durable-\(i)", source: "웹 공지", account: "fixture", author: "fixture", timestamp: date,
                           subject: "서로 다른 공지 \(i)", body: "일정과 내용을 확인할 수 있는 충분한 길이의 공지 본문입니다. 항목 \(i)",
                           link: URL(string: "https://example.invalid/\(i)")!)
            }
        }
        let first = items(at: start)
        let service = BriefingService(directory: root, collect: {
            [BriefingHarvestRecord(checkpointKey: "web", sourceName: "웹 공지", items: first)]
        }, classify: { batch in
            if batch.count == 1 { throw LocalInferenceStop(message: "fixture memory pressure") }
            return batch.map { ClassifiedItem(sourceItem: $0, category: .reference, summary: $0.subject,
                                             reason: "공지", importance: 2, nextAction: "", deadline: "", confidence: 0.9) }
        })
        await #expect(throws: LocalInferenceStop.self) { try await service.run(range: .sinceLastSuccess) { _, _, _ in } }
        let journal = try HarvestRecoveryStore(directory: root).load()
        #expect(journal.first?.analysis?.items.count == size)
        #expect(StateStore(directory: root).load().checkpoints.isEmpty)
        #expect(StateStore(directory: root).load().lastSuccessAt == nil)
        let fresh = items(at: start.addingTimeInterval(60))
        #expect(SourceFingerprint.of(first[0]) == SourceFingerprint.of(fresh[0]))
        let retry = BriefingService(directory: root, collect: {
            [BriefingHarvestRecord(checkpointKey: "web", sourceName: "웹 공지", items: fresh)]
        }, classify: { batch in
            #expect(batch.count == 1)
            return batch.map { ClassifiedItem(sourceItem: $0, category: .reference, summary: $0.subject,
                                             reason: "공지", importance: 2, nextAction: "", deadline: "", confidence: 0.9) }
        })
        let daily = try await retry.run(range: .sinceLastSuccess) { _, _, _ in }
        #expect(daily.items.count == first.count)
        #expect(try HarvestRecoveryStore(directory: root).load().isEmpty)
        var changed = BriefingPreferences.defaults
        changed.userInstructions += "수정된 기준"
        #expect(try BriefingAnalysisCache.context(preferences: changed, corrections: "", day: "day")
                != BriefingAnalysisCache.context(preferences: .defaults, corrections: "", day: "day"))
        #expect(try BriefingAnalysisCache.context(preferences: .defaults, corrections: "", day: "next")
                != BriefingAnalysisCache.context(preferences: .defaults, corrections: "", day: "day"))
    }

    @Test("짧은 응답 ID를 원본에 연결하고 잘못된 ID와 빈 응답은 소스 실패로 남긴다")
    func responseMapping() throws {
        let item = SourceItem(id: "https://example.invalid/long-original-id", source: "웹 공지", account: "fixture",
                              author: "fixture", timestamp: Date(), subject: "공지", body: "충분한 원문입니다.",
                              link: URL(string: "https://example.invalid")!)
        func output(id: String, category: String = "reference", summary: String = "일정 안내",
                    facts: String = "학내 행사 안내", reason: String = "선택 참여") throws -> String {
            let value: [String: Any] = ["items": [["source_id": id, "category": category, "summary": summary,
                "facts": facts, "reason": reason, "importance": 2, "next_action": "", "deadline": ""]]]
            return String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
        }
        let sources = ["item-1": item]
        let result = try LocalClassifier.decodeClassification(output(id: "item-1"), sources: sources, ordered: [item])
        #expect(result.map(\.sourceItem.id) == [item.id])
        var missingReason = try JSONSerialization.jsonObject(with: Data(output(id: "item-1").utf8)) as! [String: [[String: Any]]]
        missingReason["items"]![0].removeValue(forKey: "reason")
        let noReasonJSON = String(decoding: try JSONSerialization.data(withJSONObject: missingReason), as: UTF8.self)
        let noReason = try LocalClassifier.decodeClassification(noReasonJSON, sources: sources, ordered: [item])
        #expect(noReason.first?.sourceItem.id == item.id)
        #expect(noReason.first?.category == .reference)
        #expect(noReason.first?.summary == "일정 안내")
        #expect(noReason.first?.reason == "")
        let minimal = #"{"items":[{"source_id":"item-1","category":"reference","display_summary":"행사 일정 안내입니다."}]}"#
        let descriptive = try LocalClassifier.decodeClassification(minimal, sources: sources, ordered: [item])
        #expect(descriptive.first?.deadline == "")
        #expect(descriptive.first?.displaySummary == "행사 일정 안내입니다.")
        #expect(throws: AgentError.self) {
            try LocalClassifier.decodeClassification(#"{"items":[{"source_id":"item-1","summary":"카테고리가 빠짐"}]}"#,
                                                     sources: sources, ordered: [item])
        }


        let excluded = try LocalClassifier.decodeClassification(output(id: "item-1", category: "excluded", summary: ""),
                                                              sources: sources, ordered: [item])
        #expect(excluded.first?.category == .excluded)
        for raw in [try output(id: "wrong-id"), try output(id: "item-1", summary: "", facts: "", reason: ""),
                    try output(id: "item-1", category: "excluded", summary: "", facts: "", reason: "")] {
            #expect(throws: AgentError.self) {
                try LocalClassifier.decodeClassification(raw, sources: sources, ordered: [item])
            }
        }
    }

    @Test("명시적인 문법 오류만 재시도하고 캐시 패닉은 즉시 중단한다")
    func grammarRecovery() throws {
        var request = URLRequest(url: URL(string: "http://localhost/api/generate")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: ["model": "existing-model", "think": false,
            "system": "original", "prompt": "evidence", "format": ["type": "object"], "options": ["num_predict": 4500]])
        let error = Data(#"{"error":"failed to parse grammar"}"#.utf8)
        let recovery = try LocalClassifier.grammarRecoveryRequest(request, status: 500, body: error)
        let retry = try #require(recovery)
        let object = try JSONSerialization.jsonObject(with: retry.httpBody!) as? [String: Any]
        let payload = try #require(object)
        #expect(payload["model"] as? String == "existing-model")
        #expect(payload["prompt"] as? String == "evidence")
        #expect(payload["format"] == nil)
        #expect((payload["system"] as? String)?.contains("schema") == true)
        #expect(try LocalClassifier.grammarRecoveryRequest(retry, status: 500, body: error) == nil)
        #expect(try LocalClassifier.grammarRecoveryRequest(request, status: 404, body: error) == nil)
        #expect(try LocalClassifier.grammarRecoveryRequest(request, status: 500, body: Data(#"{"error":"out of memory"}"#.utf8)) == nil)
        for message in ["mlx runner failed: panic: cache: offset 4106 exceeds 4105 stored keys", "llama runner process terminated: status 2", "grammar panic: cache: offset 2 exceeds 1 stored keys"] {
            let body = try JSONSerialization.data(withJSONObject: ["error": message])
            #expect(try LocalClassifier.grammarRecoveryRequest(request, status: 500, body: body) == nil)
        }
    }

    @Test("뒤 배치 실패가 앞 배치를 없애지 않고 재실행은 실패 원문만 처리한다")
    func batchesSurvive() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let size = AppConfig.classificationBatchSize
        let items = (0...size).map { index in
            SourceItem(id: "batch-\(index)", source: "Gmail", account: "fixture", author: "fixture", timestamp: Date(),
                subject: "서로 다른 일정 \(index)", body: "본문 근거가 충분한 새 공지입니다. 준비할 자료와 안내된 일정을 확인하세요. 항목 \(index)",
                link: URL(string: "https://example.invalid/\(index)")!)
        }
        let record = BriefingHarvestRecord(checkpointKey: "gmail", sourceName: "Gmail", items: items)
        let service = BriefingService(directory: root, collect: { [record] }, classify: { batch in
            if batch.count == 1 { throw AgentError.processFailed("fixture runner crashed HTTP 500") }
            return batch.map { ClassifiedItem(sourceItem: $0, category: .reference, summary: "새 일정 확인", reason: "공지", importance: 3, nextAction: "원문 확인", deadline: "", confidence: 0.9) }
        })
        let daily = try await service.run(range: .sinceLastSuccess) { _, _, _ in }
        #expect(daily.items.count == size)
        #expect(daily.failures.contains { $0.contains("runner crashed") })
        #expect(try HarvestRecoveryStore(directory: root).load().flatMap(\.items).count == items.count)
        let retry = BriefingService(directory: root, collect: { [] }, classify: { batch in
            #expect(batch.count == 1)
            return batch.map { ClassifiedItem(sourceItem: $0, category: .reference, summary: "남은 일정 확인", reason: "공지", importance: 3, nextAction: "원문 확인", deadline: "", confidence: 0.9) }
        })
        let recovered = try await retry.run(range: .sinceLastSuccess) { _, _, _ in }
        #expect(recovered.items.count == items.count)
        #expect(try HarvestRecoveryStore(directory: root).load().isEmpty)
    }

    @Test("전체 분류 실패도 실제 원인을 저장한다")
    func totalFailureExplainsCause() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let item = SourceItem(id: "failure", source: "Gmail", account: "fixture", author: "fixture", timestamp: Date(),
            subject: "새 공지", body: "분류를 위한 충분한 길이의 본문입니다. 다음 주 일정을 확인해 주세요.", link: URL(string: "https://example.invalid")!)
        let service = BriefingService(directory: root, collect: { [BriefingHarvestRecord(checkpointKey: "gmail", sourceName: "Gmail", items: [item])] }, classify: { _ in throw AgentError.processFailed("runner exit status 2") })
        do {
            _ = try await service.run(range: .sinceLastSuccess) { _, _, _ in }
            Issue.record("실패해야 합니다")
        } catch {
            #expect(error.localizedDescription.contains("runner exit status 2"))
            #expect(StateStore(directory: root).load().lastError?.contains("runner exit status 2") == true)
        }
    }
}
#endif
