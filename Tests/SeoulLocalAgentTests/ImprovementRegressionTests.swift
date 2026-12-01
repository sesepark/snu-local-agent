import Foundation
import AppKit
import PDFKit
import CoreText
#if canImport(Testing)
import Testing
@testable import SeoulLocalAgent

@Suite("앱 전반 개선 회귀")
struct ImprovementRegressionTests {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "improvement-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private static func item(_ id: String, source: String) -> SourceItem {
        SourceItem(id: id, source: source, account: "fixture", author: "fixture", timestamp: Date(),
                   subject: "검토할 새 공지", body: "수업의 새 일정과 준비할 자료를 확인해 주세요. 충분한 원문 근거를 가진 공지입니다.",
                   link: URL(string: "https://example.invalid/" + id)!, stableID: id)
    }
    private static func classify(_ items: [SourceItem]) -> [ClassifiedItem] {
        items.map { ClassifiedItem(sourceItem: $0, category: .reference, summary: "새 공지의 내용을 확인하세요.", reason: "새 공지", importance: 3, nextAction: "원문 확인", deadline: "", confidence: 0.9) }
    }

    @Test("분류 실패 소스는 커서를 유지하고, 사라진 원문도 복구 기록에서 다시 처리한다")
    func classificationFailureRecovery() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let stateStore = StateStore(directory: root)
        let old = Date(timeIntervalSince1970: 1000)
        var initial = PersistentState(); initial.checkpoints = ["gmail": old, "slack": old]
        try stateStore.save(initial)
        let receipt = root.appending(path: "collector-seen.json")
        let gmail = BriefingHarvestRecord(checkpointKey: "gmail", sourceName: "Gmail", items: [Self.item("mail", source: "Gmail")], writes: [HarvestWrite(destination: receipt, data: Data("{}".utf8))])
        let slack = BriefingHarvestRecord(checkpointKey: "slack", sourceName: "Slack", items: [Self.item("chat", source: "Slack")])
        let first = BriefingService(directory: root, collect: { [gmail, slack] }, classify: { items in
            if items.first?.source == "Gmail" { throw AgentError.processFailed("모델 실패") }
            return Self.classify(items)
        })
        let result = try await first.run(range: .sinceLastSuccess) { _, _, _ in }
        #expect(result.failures.contains { $0.contains("Gmail 분류") })
        #expect(stateStore.load().checkpoints["gmail"] == old)
        #expect(stateStore.load().checkpoints["slack"]! > old)
        #expect(!FileManager.default.fileExists(atPath: receipt.path))
        #expect(try HarvestRecoveryStore(directory: root).load().flatMap(\.items).map(\.id) == ["mail"])
        let retry = BriefingService(directory: root, collect: { [] }, classify: { Self.classify($0) })
        let recovered = try await retry.run(range: .sinceLastSuccess) { _, _, _ in }
        #expect(recovered.items.filter { $0.id == "mail" }.count == 1)
        #expect(recovered.items.contains { $0.id == "chat" })
        #expect(stateStore.load().checkpoints["gmail"]! > old)
        #expect(FileManager.default.fileExists(atPath: receipt.path))
        #expect(try HarvestRecoveryStore(directory: root).load().isEmpty)
    }

    @Test("브리핑 저장 실패는 수집 표식을 확정하지 않고 복구 기록을 남긴다")
    func failedSaveDoesNotAcknowledge() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let receipt = root.appending(path: "seen.json")
        let record = BriefingHarvestRecord(checkpointKey: "web", sourceName: "웹 공지", items: [Self.item("notice", source: "웹 공지")], writes: [HarvestWrite(destination: receipt, data: Data("{}".utf8))])
        let service = BriefingService(directory: root, collect: {
            try FileManager.default.createDirectory(at: root.appending(path: "state.json"), withIntermediateDirectories: true)
            return [record]
        }, classify: { Self.classify($0) })
        await #expect(throws: (any Error).self) { try await service.run(range: .sinceLastSuccess) { _, _, _ in } }
        #expect(!FileManager.default.fileExists(atPath: receipt.path))
        #expect(try HarvestRecoveryStore(directory: root).load().flatMap(\.items).count == 1)
    }

    @Test("실패한 모의 실행은 상태·처리 표식·복구 기록을 쓰지 않는다")
    func shadowFailureIsReadOnly() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = StateStore(directory: root); try store.save(PersistentState())
        let stateURL = root.appending(path: "state.json"); let before = try Data(contentsOf: stateURL)
        let record = BriefingHarvestRecord(checkpointKey: "gmail", sourceName: "Gmail", items: [Self.item("m", source: "Gmail")])
        let service = BriefingService(directory: root, collect: { [record] }, classify: { _ in throw AgentError.processFailed("실패") })
        await #expect(throws: (any Error).self) { try await service.run(range: .sinceLastSuccess, persists: false) { _, _, _ in } }
        #expect(try Data(contentsOf: stateURL) == before)
        #expect(!FileManager.default.fileExists(atPath: HarvestRecoveryStore(directory: root).url.path))
    }

    @Test("손상된 주요 저장소는 빈 상태로 덮어쓰지 않는다")
    func damagedArchivesArePreserved() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("{damaged".utf8)
        for name in ["state.json", "briefing-archive.json"] { try bytes.write(to: root.appending(path: name)) }
        #expect(StateStore(directory: root).loadResult.issue != nil)
        #expect(throws: (any Error).self) { try StateStore(directory: root).save(PersistentState()) }
        #expect(throws: (any Error).self) { try BriefingArchiveStore(directory: root).save(BriefingArchiveState()) }
        for name in ["state.json", "briefing-archive.json"] { #expect(try Data(contentsOf: root.appending(path: name)) == bytes) }
    }

    @Test("직전 사본은 한 개만 보존하고 소유자만 읽을 수 있다")
    func privateLastGoodBackup() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "state.json")
        try LocalFileStorage.write(Data(#"{"version":1}"#.utf8), to: url)
        try LocalFileStorage.write(Data(#"{"version":2}"#.utf8), to: url)
        let backup = url.appendingPathExtension("previous")
        #expect(try String(contentsOf: backup, encoding: .utf8).contains(":1"))
        #expect((try FileManager.default.attributesOfItem(atPath: backup.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test("PDF 되돌리기는 전체 용량과 단계 상한을 모두 지킨다")
    func boundedUndo() {
        var history = BoundedUndoHistory(byteLimit: 10, countLimit: 2)
        let first = history.append(Data(repeating: 1, count: 6)); #expect(first)
        let second = history.append(Data(repeating: 2, count: 6)); #expect(second)
        #expect(history.bytes == 6)
        #expect(history.popLast() == Data(repeating: 2, count: 6))
        let third = history.append(Data(repeating: 3, count: 4)); #expect(third)
        let oversized = history.append(Data(repeating: 4, count: 11)); #expect(!oversized)
        #expect(history.isEmpty)
    }

    @Test("비동기 파일 로딩이 거꾸로 끝나도 입력 순서는 유지한다")
    func orderedDrops() {
        let urls = DroppedURLs()
        urls.append(URL(fileURLWithPath: "/third.pdf"), at: 2)
        urls.append(URL(fileURLWithPath: "/first.pdf"), at: 0)
        urls.append(URL(fileURLWithPath: "/second.pdf"), at: 1)
        #expect(urls.all.map(\.lastPathComponent) == ["first.pdf", "second.pdf", "third.pdf"])
    }

    @Test("사용량 제한과 인증 오류는 복구 방법이 다르다")
    func gmailErrorClassification() {
        #expect(GmailReadPolicy.failure("403 rateLimitExceeded: Quota exceeded") == .rateLimited)
        #expect(GmailReadPolicy.failure("invalid_grant: refresh token expired") == .authentication)
        #expect(GmailReadPolicy.failure("connection refused") == .other)
    }

    @Test("짧게 끝나는 프로세스와 제한 시간 초과는 모두 정상 종료한다")
    func processDeadline() async throws {
        _ = try await ProcessRunner().run("/usr/bin/true", [], expectsStandardOutput: false, timeout: 2)
        await #expect(throws: (any Error).self) { try await ProcessRunner().run("/bin/sleep", ["10"], expectsStandardOutput: false, timeout: 0.05) }
    }

    @Test("로컬 모델 큐는 취소된 대기를 건너뛰고 사용권을 반납한다")
    func modelQueueCancellation() async throws {
        let queue = LocalModelCoordinator()
        let held = try await queue.acquire("첫 작업")
        let cancelled = Task { try await queue.acquire("취소할 작업") }
        for _ in 0..<1000 { if await queue.snapshot().waiting.count == 1 { break }; await Task.yield() }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        await queue.release(held)
        let next = try await queue.acquire("다음 작업")
        #expect(await queue.snapshot().active == "다음 작업")
        await queue.release(next)
        #expect(await queue.snapshot().active == nil)
    }

    @Test("PDF의 빈 쪽을 건너뛰어도 원본 쪽 번호를 유지하고 선택한 쪽만 다시 읽는다")
    func pdfPageNumbers() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "pages.pdf")
        let data = NSMutableData(); var bounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        let consumer = try #require(CGDataConsumer(data: data))
        let context = try #require(CGContext(consumer: consumer, mediaBox: &bounds, nil))
        for text in ["First original page with enough embedded lecture text to bypass OCR.", "", "Third original page with enough embedded lecture text to bypass OCR."] {
            context.beginPDFPage(nil)
            if !text.isEmpty {
                context.textPosition = CGPoint(x: 40, y: 600)
                let line = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.black])
                CTLineDraw(CTLineCreateWithAttributedString(line), context)
            }
            context.endPDFPage()
        }
        context.closePDF(); try (data as Data).write(to: url)
        let result = try await DocumentRecognizer.run(fileURL: url) { _ in }
        #expect(result.pageCount == 3)
        #expect(result.unreadPages == [2])
        #expect(result.text.contains("## 3쪽\nThird original"))
        #expect(result.pageTexts[2]?.contains("인식된 글자 없음") == true)
        let selected = try await DocumentRecognizer.run(fileURL: url, pageNumbers: [3]) { _ in }
        #expect(Set(selected.pageTexts.keys) == [3])
    }

    private actor Attempts {
        var counts: [String: Int] = [:]
        func next(_ name: String) -> Int { counts[name, default: 0] += 1; return counts[name]! }
        func count(_ name: String) -> Int { counts[name, default: 0] }
    }
    private struct FlakyWorker: BatchToolWorker {
        let attempts: Attempts
        var accepts: Set<String> { ["txt"] }
        var concurrency: Int { 1 }
        var saveSuffix: String { "test" }
        func outputExtension(for source: URL) -> String { "txt" }
        func inspect(_ source: URL) async throws -> ToolJobInfo { .init(detail: "fixture", estimatedSeconds: 0.1) }
        func run(_ source: URL, to destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> ToolOutcome {
            let count = await attempts.next(source.lastPathComponent)
            if source.lastPathComponent == "b.txt", count == 1 { throw AgentError.processFailed("첫 실행 실패") }
            try LocalFileStorage.write(Data("done".utf8), to: destination)
            return ToolOutcome(output: destination, detail: "done", headline: "done")
        }
    }
    @MainActor @Test("실패한 파일만 다시 실행하고 성공한 파일과 결과 ID는 보존한다")
    func retriesOnlyFailedFiles() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let inputs = ["a.txt", "b.txt"].map { root.appending(path: $0) }
        for url in inputs { try Data("input".utf8).write(to: url) }
        let attempts = Attempts()
        let model = BatchToolModel(name: "Fixture", idleStatus: "idle", history: ToolHistory(directory: root), resultDirectory: root.appending(path: "results"))
        model.load(inputs, worker: FlakyWorker(attempts: attempts))
        for _ in 0..<200 { if !model.isRunning { break }; try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.failedCount == 1)
        let firstID = try #require(model.jobs.first(where: \.isFinished)?.id)
        model.retryFailed()
        for _ in 0..<200 { if !model.isRunning { break }; try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.jobs.allSatisfy { $0.isFinished })
        #expect(model.jobs.contains { $0.id == firstID })
        #expect(await attempts.count("a.txt") == 1)
        #expect(await attempts.count("b.txt") == 2)
    }

    @MainActor @Test("지난 약속은 미완료에서 제외하지만 캘린더의 명시된 마감은 남긴다")
    func appointmentsAndDeadlines() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let now = Date(); let past = now.addingTimeInterval(-2 * 86_400)
        func entry(_ id: String, _ title: String) -> ClassifiedItem {
            let source = SourceItem(id: id, source: SourceName.calendar, account: "fixture", author: "fixture", timestamp: past, subject: title, body: "캘린더에 직접 작성한 일정입니다.", link: URL(string: "https://example.invalid")!)
            return ClassifiedItem(sourceItem: source, category: .action, summary: title, reason: "사용자 일정", importance: 5, nextAction: "확인", deadline: ISO8601DateFormatter().string(from: past), confidence: 1, pinnedByUserRule: true)
        }
        let appointment = entry("meeting", "팀 점심 회의")
        let deadline = entry("deadline", "과제 제출 마감")
        #expect(CalendarEntryPolicy.isAppointment(appointment))
        #expect(!CalendarEntryPolicy.isAppointment(deadline))
        var state = PersistentState()
        let key = BriefingService.dateKey(now)
        state.dailyBriefings[key] = DailyBriefing(dateKey: key, items: [appointment, deadline], sourceCounts: [:], failures: [], notionURL: nil, updatedAt: now)
        let store = StateStore(directory: root); try store.save(state)
        let model = BriefingArchiveModel(stateStore: store, archiveStore: BriefingArchiveStore(directory: root), preferences: BriefingPreferences())
        #expect(model.overdue(now: now).map { $0.item.id } == ["deadline"])
        #expect(model.datedEntries(now: now).first { $0.entry.item.id == "meeting" }?.kind == .appointment)
    }

    @Test("복구 기록은 완료 뒤 원문 사본을 남기지 않는다")
    func transientJournalDoesNotKeepBackup() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = HarvestRecoveryStore(directory: root)
        try store.save([BriefingHarvestRecord(checkpointKey: "gmail", sourceName: "Gmail", items: [Self.item("private", source: "Gmail")])])
        try store.save([])
        #expect(!FileManager.default.fileExists(atPath: store.url.appendingPathExtension("previous").path))
        #expect(try store.load().isEmpty)
    }

    @Test("받아쓰기는 다음 사용권을 먼저 받되 실행 중인 작업을 밀어내지 않는다")
    func interactiveQueuePriority() async throws {
        let queue = LocalModelCoordinator(); let first = try await queue.acquire("실행 중")
        let background = Task { try await queue.acquire("일반 작업") }
        let interactive = Task { try await queue.acquire("받아쓰기", interactive: true) }
        for _ in 0..<1000 { if await queue.snapshot().waiting.count == 2 { break }; await Task.yield() }
        #expect(await queue.snapshot().active == "실행 중")
        await queue.release(first)
        let priority = try await interactive.value
        #expect(await queue.snapshot().active == "받아쓰기")
        await queue.release(priority)
        let ordinary = try await background.value
        #expect(await queue.snapshot().active == "일반 작업")
        await queue.release(ordinary)
    }

    @Test("저장 공간 집계는 실제 도구 폴더를 찾고 바깥 경로와 심볼릭 링크를 제외한다")
    func resultStorageOwnership() throws {
        let directory = try directory(); defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.appending(path: "ProcessingResults")
        let folder = root.appending(path: "Convert", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 150).write(to: folder.appending(path: "result.pdf"))
        let outside = directory.appending(path: "exports", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let link = root.appending(path: "outside-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        #expect(ResultStorage.owned(folder, root: root))
        #expect(!ResultStorage.owned(outside, root: root))
        #expect(!ResultStorage.owned(link, root: root))
        let entries = ResultStorage.inspect(root: root)
        #expect(entries.count == 1)
        #expect(entries.first?.bytes == 150)
    }

}
#endif
