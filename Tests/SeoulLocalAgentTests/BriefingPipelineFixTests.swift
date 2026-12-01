#if canImport(Testing)
import Testing
import Foundation
@testable import SeoulLocalAgent

/// The briefing run, the files it rewrites, and the 녹음 library's bookkeeping.
@Suite("브리핑 실행·저장·녹음 정리 회귀", .serialized)
struct BriefingPipelineFixTests {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "pipeline-fix-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func record(_ source: String = "웹 공지") -> BriefingHarvestRecord {
        BriefingHarvestRecord(checkpointKey: "fixture", sourceName: source, items: [
            SourceItem(id: "fixture-1", source: source, account: "fixture", author: "fixture", timestamp: Date(),
                       subject: "확인 요청", body: "다음 주 일정과 제출 기한을 확인해 주세요. 분류를 위한 충분한 본문입니다.",
                       link: URL(string: "https://example.invalid/1")!)
        ])
    }

    private func classified(_ batch: [SourceItem]) -> [ClassifiedItem] {
        batch.map {
            ClassifiedItem(sourceItem: $0, category: .reference, summary: "일정과 기한 확인", reason: "공지",
                           importance: 3, nextAction: "원문 확인", deadline: "", confidence: 0.9)
        }
    }

    @Test("멈춰 있던 Gmail 커서도 30일보다 오래된 범위를 다시 읽지 않는다")
    func gmailCursorIsFloored() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = Date().addingTimeInterval(-90 * 86_400)
        var state = PersistentState()
        state.checkpoints["gmail"] = old
        try StateStore(directory: root).save(state)
        let records = [record()]
        let service = BriefingService(directory: root, collect: { records }, classify: { classified($0) })
        let daily = try await service.run(range: .sinceLastSuccess, persists: false) { _, _, _ in }
        let range = try #require(daily.collectionRange)
        #expect(!range.contains(old.formatted(date: .abbreviated, time: .shortened)))
    }

    @Test("실행 중에 다른 날을 고쳐도 실행이 끝날 때 되돌리지 않는다")
    func runDoesNotOverwriteConcurrentEdits() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = StateStore(directory: root)
        try store.save(PersistentState())
        let records = [record()]
        let service = BriefingService(directory: root, collect: { records }, classify: { batch in
            // What 다시 분석 or a Notion export does while the run is classifying.
            var current = store.load()
            current.dailyBriefings["26/01/02"] = DailyBriefing(dateKey: "26/01/02", items: [], sourceCounts: [:], failures: [],
                                                               notionURL: URL(string: "https://www.notion.so/fixture"), updatedAt: Date())
            try store.save(current)
            return classified(batch)
        })
        _ = try await service.run(range: .sinceLastSuccess) { _, _, _ in }
        let saved = store.load()
        #expect(saved.dailyBriefings["26/01/02"]?.notionURL?.absoluteString == "https://www.notion.so/fixture")
        #expect(saved.dailyBriefings[BriefingService.dateKey(Date())] != nil)
    }

    @Test("실행 중에 다시 분석한 오늘 항목과 Notion 주소는 실행 결과가 덮지 않는다")
    func todayKeepsEditsMadeDuringRun() {
        func item(_ id: String, _ summary: String) -> ClassifiedItem {
            ClassifiedItem(sourceItem: SourceItem(id: id, source: "Gmail", account: "a", author: "b", timestamp: Date(timeIntervalSince1970: 1),
                                                  subject: "s", body: "", link: URL(string: "https://example.invalid/\(id)")!),
                           category: .reference, summary: summary, reason: "r", importance: 3, nextAction: "", deadline: "")
        }
        let start = DailyBriefing(dateKey: "26/01/02", items: [item("1", "old"), item("2", "old")], sourceCounts: [:], failures: [],
                                  notionURL: nil, updatedAt: Date(timeIntervalSince1970: 1))
        var disk = start
        disk.items[0] = item("1", "다시 분석함")
        disk.notionURL = URL(string: "https://www.notion.so/today")
        let run = DailyBriefing(dateKey: "26/01/02", items: [item("1", "carried"), item("2", "new"), item("3", "new")],
                                sourceCounts: [:], failures: [], notionURL: nil, updatedAt: Date())
        let result = BriefingService.reconciled(run, startedFrom: start, onDisk: disk)
        let byID = Dictionary(uniqueKeysWithValues: result.items.map { ($0.trackingID, $0.summary) })
        #expect(byID == ["1": "다시 분석함", "2": "new", "3": "new"])
        #expect(result.notionURL?.absoluteString == "https://www.notion.so/today")
        #expect(BriefingService.reconciled(run, startedFrom: nil, onDisk: nil).items.count == 3)
    }

    @Test("실행 도중 읽을 수 없게 된 state.json은 성공이든 실패든 빈 상태로 덮지 않는다")
    func neverSavesEmptyStateOverUnreadableFile() async throws {
        for failsDuringRun in [false, true] {
            let root = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let store = StateStore(directory: root)
            var state = PersistentState()
            state.lastSuccessAt = Date(timeIntervalSince1970: 1_800_000_000)
            try store.save(state)
            let stateURL = root.appending(path: "state.json")
            let records = [record()]
            let service = BriefingService(directory: root, collect: { records }, classify: { batch in
                try Data("{ damaged".utf8).write(to: stateURL)
                if failsDuringRun { throw LocalInferenceStop(message: "fixture") }
                return classified(batch)
            })
            await #expect(throws: (any Error).self) { try await service.run(range: .sinceLastSuccess) { _, _, _ in } }
            #expect(try String(contentsOf: stateURL, encoding: .utf8) == "{ damaged")
        }
    }

    @Test("HTTP 상태는 독립된 숫자로만 읽는다 — 스레드 ID 속 429는 사용량 제한이 아니다")
    func gmailStatusIsAWholeToken() {
        #expect(GmailReadPolicy.failure("googleapi: Error 429: Too Many Requests") == .rateLimited)
        #expect(GmailReadPolicy.failure("Google API error (429 RESOURCE_EXHAUSTED)") == .rateLimited)
        #expect(GmailReadPolicy.failure("thread 18f4a429c0d not found") == .other)
        #expect(GmailReadPolicy.failure("read 14290 bytes then EOF") == .other)
        #expect(GmailReadPolicy.failure("HTTP 401") == .authentication)
    }

    @Test("읽지 못한 전사 기록과 녹음 이름표는 빈 것으로 덮어쓰지 않는다")
    @MainActor
    func unreadableArchivesAreNotOverwritten() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let transcripts = root.appending(path: "transcripts.json")
        try Data("{ damaged".utf8).write(to: transcripts)
        let archive = TranscriptArchive.load(url: transcripts)
        #expect(archive.loadIssue != nil)
        #expect(archive.saveReportingFailure(url: transcripts) != nil)
        #expect(archive.saveReportingFailure(url: transcripts) != nil)
        #expect(try String(contentsOf: transcripts, encoding: .utf8) == "{ damaged")

        let labels = root.appending(path: "recording-labels.json")
        try Data("{ damaged".utf8).write(to: labels)
        let organizer = RecordingOrganizer(store: RecordingLabelStore(directory: root))
        #expect(organizer.error != nil)
        organizer.addTag("회로이론", to: "app:/tmp/a.m4a")
        #expect(try String(contentsOf: labels, encoding: .utf8) == "{ damaged")

        // A readable archive still saves and reads back.
        let fresh = root.appending(path: "fresh.json")
        var good = TranscriptArchive()
        good.externalRecordings["x"] = ArchivedRecordingMetadata(id: "x", title: "t", path: "/tmp/x", date: Date(timeIntervalSince1970: 1), duration: 1)
        #expect(good.saveReportingFailure(url: fresh) == nil)
        #expect(TranscriptArchive.load(url: fresh).externalRecordings["x"]?.title == "t")
    }

    @Test("검증을 건너뛰어도 밖에서 망가진 파일은 여전히 덮어쓰지 않고, 직전 본은 남긴다")
    func validationStillCatchesExternalDamage() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = StateStore(directory: root)
        var state = PersistentState()
        state.lastError = "first"
        try store.save(state)
        state.lastError = "second"
        try store.save(state)
        let previous = root.appending(path: "state.json.previous")
        #expect(try JSONDecoder().decode(PersistentState.self, from: Data(contentsOf: previous)).lastError == "first")
        try Data("{ damaged".utf8).write(to: root.appending(path: "state.json"))
        #expect(throws: (any Error).self) { try store.save(state) }
        #expect(try String(contentsOf: root.appending(path: "state.json"), encoding: .utf8) == "{ damaged")
    }

    @Test("한 번의 해석으로 보관함과 상태 줄을 함께 읽는다")
    func healthFromOneLoad() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = StateStore(directory: root)
        var state = PersistentState()
        state.lastSuccessAt = Date(timeIntervalSince1970: 1_800_000_000)
        state.dailyBriefings["26/01/02"] = DailyBriefing(dateKey: "26/01/02", items: [], sourceCounts: [:], failures: ["Gmail: 실패"],
                                                         notionURL: nil, updatedAt: Date(timeIntervalSince1970: 1_800_000_000))
        try store.save(state)
        let health = BriefingHealth.load(store: store)
        #expect(health.lastSuccessAt == state.lastSuccessAt)
        #expect(health.newestDateKey == "26/01/02")
        #expect(health.failures == ["Gmail: 실패"])
        let snapshot = BriefingArchiveModel.readDisk(stateStore: store, archiveStore: BriefingArchiveStore(directory: root),
                                                    etlSnapshotURL: root.appending(path: "etl-deadlines.json"), readsPreferences: false)
        #expect(snapshot.issue == nil)
        #expect(snapshot.health == health)
        #expect(snapshot.state.dailyBriefings.keys.sorted() == ["26/01/02"])
    }

    @Test("파일 이름을 바꾸면 이름과 태그가 따라가고, 지우면 함께 지워진다")
    @MainActor
    func labelsFollowRenameAndDelete() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RecordingLabelStore(directory: root)
        let organizer = RecordingOrganizer(store: store)
        let take = RecordingItem(id: "app:/tmp/a.m4a", source: .app, title: "a", url: URL(fileURLWithPath: "/tmp/a.m4a"),
                                 date: Date(), duration: 60, isLocallyAvailable: true)
        organizer.rename(take, to: "회로이론 3주차")
        organizer.addTag("회로이론", to: take.id)
        organizer.move(from: take.id, to: "app:/tmp/b.m4a")
        #expect(organizer.labels(for: "app:/tmp/b.m4a").title == "회로이론 3주차")
        #expect(organizer.tags(for: "app:/tmp/b.m4a") == ["회로이론"])
        // The name field commits when the panel disappears, just after the rename.
        organizer.rename(take, to: "회로이론 3주차")
        #expect(organizer.labels[take.id] == nil)
        #expect(RecordingOrganizer(store: store).labels.keys.sorted() == ["app:/tmp/b.m4a"])
        organizer.forget("app:/tmp/b.m4a")
        #expect(RecordingOrganizer(store: store).labels.isEmpty)
    }

    @Test("남은 전사 시간은 이 실행의 속도로, 없으면 지난 실행의 실측으로만 잰다")
    @MainActor
    func transcriptionTimeIsMeasured() {
        let meter = TranscriptionMeter()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        meter.record(recognized: 0.1, at: start)
        #expect(meter.remainingRecognition(now: start) == nil)
        meter.record(recognized: 0.2, at: start.addingTimeInterval(10))
        // 0.1 per 10 s → 0.8 left → 80 s, 5 s of which have already passed.
        #expect(abs((meter.remainingRecognition(now: start.addingTimeInterval(15)) ?? 0) - 75) < 0.001)
        #expect(meter.recognized == 0.2)

        func run(_ id: String, seconds: TimeInterval, model: ASRModelChoice = .qwen17B) -> TranscriptRun {
            TranscriptRun(id: UUID(), recordingID: id, createdAt: start, completedAt: start, duration: seconds,
                          settings: .init(asrModel: model, diarization: .disabled, timestampMode: TranscriptionTimestampMode.none, language: .korean),
                          backend: nil, text: "x", segments: [], engineVersion: "fixture", isLegacy: false)
        }
        let runs = [run("a", seconds: 300), run("b", seconds: 360), run("c", seconds: 3_000), run("d", seconds: 50, model: .qwen06B8Bit)]
        let audio = ["a": 3_600.0, "b": 3_600.0, "c": 3_600.0, "d": 3_600.0]
        let ratio = TranscriptionMeter.measuredRatio(runs: runs, audioDurations: audio, model: .qwen17B,
                                                     diarization: .disabled, timestampMode: TranscriptionTimestampMode.none)
        #expect(ratio == 360.0 / 3_600.0)
        #expect(TranscriptionMeter.measuredRatio(runs: runs, audioDurations: audio, model: .qwen06B,
                                                 diarization: .disabled, timestampMode: TranscriptionTimestampMode.none) == nil)
    }
}
#endif
