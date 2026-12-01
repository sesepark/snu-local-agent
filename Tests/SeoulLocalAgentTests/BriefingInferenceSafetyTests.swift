import Foundation
import CryptoKit
import Synchronization
#if canImport(Testing)
import Testing
@testable import SeoulLocalAgent

@Suite("브리핑 추론 자원·MTP 안전성", .serialized)
struct BriefingInferenceSafetyTests {
    @Test("MTP만 제외하고 본체·설정·원본을 보존하며 재실행해도 동일하다")
    func isolatesDraftHead() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "manifests/registry.ollama.ai/library/qwen3.6/35b-a3b-nvfp4")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        let layers: [[String: Any]] = [
            ["name": "model.language_model.layers.0.weight", "digest": "sha256:target"],
            ["name": "config.json", "digest": "sha256:config"],
            ["name": "tokenizer.json", "digest": "sha256:tokenizer"],
            ["name": "mtp.fc.weight", "digest": "sha256:draft"],
            ["name": "mtp.layers.0.weight", "digest": "sha256:draft-layer"]
        ]
        let original = try JSONSerialization.data(withJSONObject: ["schemaVersion": 2, "config": ["digest": "sha256:metadata"], "layers": layers])
        try original.write(to: source)
        let digest = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
        let installed = BriefingInferenceSafety.InstalledModel(name: "qwen3.6:35b-a3b-nvfp4", size: 22, digest: digest)
        let alias = try BriefingInferenceSafety.nonSpeculativeModel(installed, root: root)
        #expect(try BriefingInferenceSafety.nonSpeculativeModel(installed, root: root) == alias)
        #expect(try Data(contentsOf: source) == original)
        let destination = root.appending(path: "manifests/registry.ollama.ai/library/\(alias.replacingOccurrences(of: ":", with: "/"))")
        let copy = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: destination)) as? [String: Any])
        let kept = try #require(copy["layers"] as? [[String: String]])
        #expect(kept.map { $0["digest"]! } == ["sha256:target", "sha256:config", "sha256:tokenizer"])
        #expect((copy["config"] as? [String: String])?["digest"] == "sha256:metadata")
        // Refuse to reuse a tampered alias or a different installation.
        try Data("{}".utf8).write(to: destination)
        #expect(throws: LocalInferenceStop.self) { try BriefingInferenceSafety.nonSpeculativeModel(installed, root: root) }
        let changed = BriefingInferenceSafety.InstalledModel(name: installed.name, size: 22, digest: "different")
        #expect(throws: LocalInferenceStop.self) { try BriefingInferenceSafety.nonSpeculativeModel(changed, root: root) }
    }

    @Test("자원 실패는 다른 소스까지 재시도하지 않고 원본·체크포인트를 보존한다")
    func stopsWholeRun() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let records = ["캘린더", "eTL", "웹 공지"].enumerated().map { index, source in
            BriefingHarvestRecord(checkpointKey: "fixture-\(index)", sourceName: source, items: [
                SourceItem(id: "fixture-\(index)", source: source, account: "fixture", author: "fixture", timestamp: Date(),
                           subject: "확인 요청", body: "다음 주 일정과 제출 기한을 확인해 주세요. 분류를 위한 충분한 본문입니다.", link: URL(string: "https://example.invalid/\(index)")!)
            ])
        }
        actor Calls {
            var count = 0
            func hit() { count += 1 }
        }
        let calls = Calls()
        let service = BriefingService(directory: root, collect: { records }, classify: { _ in
            await calls.hit()
            throw LocalInferenceStop(message: "다른 프로그램이 GPU 사용 중")
        })
        await #expect(throws: LocalInferenceStop.self) { try await service.run(range: .sinceLastSuccess) { _, _, _ in } }
        #expect(await calls.count == 1)
        #expect(try HarvestRecoveryStore(directory: root).load().flatMap(\.items).count == 3)
        let state = StateStore(directory: root).load()
        #expect(state.checkpoints.isEmpty)
        #expect(state.lastSuccessAt == nil)
        #expect(state.lastError?.contains("GPU 사용 중") == true)

        let retry = BriefingService(directory: root, collect: { [] }, classify: { batch in
            await calls.hit()
            return batch.map {
                ClassifiedItem(sourceItem: $0, category: .reference, summary: "일정과 기한 확인", reason: "공지",
                               importance: 3, nextAction: "원문 확인", deadline: "", confidence: 0.9)
            }
        })
        _ = try await retry.run(range: .sinceLastSuccess) { _, _, _ in }
        #expect(await calls.count == 4)
        #expect(try HarvestRecoveryStore(directory: root).load().isEmpty)
        let restored = StateStore(directory: root).load()
        #expect(restored.checkpoints.count == 3)
        #expect(restored.lastSuccessAt != nil)
        #expect(restored.lastError == nil)
    }

    @Test("다른 Ollama 모델이 있으면 모델 생성·해제 요청을 하지 않는다")
    func leavesOtherClientsAlone() async throws {
        SafetyProtocol.state.withLock { $0 = .init() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SafetyProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        await #expect(throws: LocalInferenceStop.self) {
            try await BriefingInferenceSafety.preflight(model: "qwen3.6:35b-a3b-nvfp4", session: session)
        }
        #expect(SafetyProtocol.state.withLock { $0.paths } == ["/api/ps"])
    }

    @Test("추론 준비는 Ollama 점유와 설치만 확인하고 자원 수치로 대기하지 않는다")
    func preflightChecksModelAvailability() async throws {
        SafetyProtocol.state.withLock { $0 = .init(otherModelLoaded: false) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SafetyProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let model = try await BriefingInferenceSafety.preflight(model: "fixture:latest", session: session)
        #expect(model == "fixture:latest")
        #expect(SafetyProtocol.state.withLock { $0.paths } == ["/api/ps", "/api/tags"])
    }

    @Test("MTP는 투기적 디코딩 롤백이 고쳐진 Ollama 0.40.4부터만 켠다")
    func speculativeDecodingVersionGate() {
        let minimum = BriefingInferenceSafety.reliableSpeculationVersion
        #expect(!BriefingInferenceSafety.isAtLeast("0.40.3", minimum))
        #expect(BriefingInferenceSafety.isAtLeast("0.40.4", minimum))
        #expect(BriefingInferenceSafety.isAtLeast("0.40.19", minimum))
        #expect(BriefingInferenceSafety.isAtLeast("0.40.20-rc0", minimum))
        #expect(BriefingInferenceSafety.isAtLeast("0.41", minimum))
        #expect(!BriefingInferenceSafety.isAtLeast("0.39.99", minimum))
        #expect(!BriefingInferenceSafety.isAtLeast("garbage", minimum))
    }

    @Test("세션을 열 때 이미 올라와 있는 모델은 누구의 것이든 거절한다 — 끝날 때 내려 버리기 때문이다")
    func refusesResidentModelAtSessionStart() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SafetyProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        // The very model this run would use, loaded by another client: unloading it
        // at the end of the session would evict someone else's model.
        for loaded in [["fixture:latest"], ["fixture"]] {
            SafetyProtocol.state.withLock { $0 = .init(otherModelLoaded: false, loadedNames: loaded) }
            await #expect(throws: LocalInferenceStop.self) {
                try await BriefingInferenceSafety.preflight(model: "fixture:latest", session: session)
            }
        }
        // Another model next to it is refused before anything else is read.
        SafetyProtocol.state.withLock { $0 = .init(otherModelLoaded: false, loadedNames: ["other:7b"]) }
        await #expect(throws: LocalInferenceStop.self) {
            try await BriefingInferenceSafety.preflight(model: "fixture:latest", session: session)
        }
        #expect(SafetyProtocol.state.withLock { $0.paths } == ["/api/ps"])
        // A briefing alias that is not the one this install would use is not ours either.
        SafetyProtocol.state.withLock { $0 = .init(otherModelLoaded: false, loadedNames: ["seoul-briefing-qwen36-no-mtp-0000:latest"]) }
        await #expect(throws: LocalInferenceStop.self) {
            try await BriefingInferenceSafety.preflight(model: "fixture:latest", session: session)
        }
        #expect(BriefingInferenceSafety.isSameModel("fixture", "fixture:latest"))
        #expect(!BriefingInferenceSafety.isSameModel("fixture:7b", "fixture:latest"))
    }

    @Test("실제 MLX 모델로 긴 본문 분류 — 명시적으로 요청한 때만 GPU 사용",
          .enabled(if: ProcessInfo.processInfo.environment["SEOUL_BRIEFING_INFERENCE_CHECK"] == "1"))
    func liveNonSpeculativeClassification() async throws {
        let body = "수강생 여러분, 중간 과제 보고서를 2026년 10월 23일 18시까지 eTL에 PDF로 제출해 주세요. 평가 비중은 20%입니다. 보고서는 서론, 방법, 결과, 논의를 포함하며 5쪽 이내입니다. " + String(repeating: "보고서 작성 참고 자료: 실험 조건과 측정 방법을 기록하고 결과를 표로 정리합니다. ", count: 85)
        let item = SourceItem(id: "inference-safety-fixture", source: "웹 공지", account: "fixture", author: "fixture", timestamp: Date(),
                              subject: "중간 과제 보고서 제출 안내", body: body, link: URL(string: "https://example.invalid/library")!)
        let result = try await LocalClassifier().classify([item])
        #expect(result.count == 1)
        #expect(result.first?.sourceItem.id == item.id)
        #expect((result.first?.confidence ?? 0) > 0, "분류 결과: \(result.first?.reason ?? "없음") / \(result.first?.summary ?? "없음")")
        #expect(!(result.first?.summary.isEmpty ?? true))
    }
}

private final class SafetyProtocol: URLProtocol, @unchecked Sendable {
    struct State: Sendable { var paths: [String] = []; var otherModelLoaded = true; var loadedNames: [String]? = nil }
    static let state = Mutex(State())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        Self.state.withLock { $0.paths.append(path) }
        let body: String
        switch path {
        case "/api/ps":
            if let names = Self.state.withLock({ $0.loadedNames }) {
                body = #"{"models":["# + names.map { #"{"name":""# + $0 + #""}"# }.joined(separator: ",") + "]}"
            } else {
                body = Self.state.withLock { $0.otherModelLoaded }
                    ? #"{"models":[{"name":"another-client-model"}]}"# : #"{"models":[]}"#
            }
        case "/api/tags":
            body = #"{"models":[{"name":"fixture:latest","size":100,"digest":"fixture"}]}"#
        default: return // Keep generation pending until cancellation.
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
#endif
