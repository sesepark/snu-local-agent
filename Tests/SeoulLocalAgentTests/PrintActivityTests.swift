import Testing
import Foundation
@testable import SeoulLocalAgent

@Suite("출력 진행 및 재급지 이미지")
struct PrintActivityTests {
    private func response(_ jobs: [[String: Any]], success: Bool = true) throws -> String {
        let data = try PropertyListSerialization.data(fromPropertyList: [
            "Tests": [["Successful": success, "ResponseAttributes": jobs]]
        ], format: .xml, options: 0)
        return String(decoding: data, as: UTF8.self)
    }

    @Test("IPP 속성 순서와 누락에 관계없이 작업별 진행량과 시간을 구분한다")
    func progressParsing() throws {
        let xml = try response([
            ["time-at-creation": 1000, "job-id": 12, "job-state": 9,
             "job-media-sheets-completed": 6],
            ["time-at-creation": 2000, "job-id": 13, "job-state": 5,
             "job-name": "한글 문서.pdf", "job-media-sheets": 10, "job-media-sheets-completed": 3,
             "job-state-reasons": ["job-printing"]],
            ["job-id": 11, "job-state": 7, "job-media-sheets-completed": 0],
            ["job-id": 13, "job-state": 5]
        ])
        #expect(PrintJobStatus.isValidResponse(xml + "\nSummary: 2 tests, 2 passed\nScore: 100%"))
        let jobs = PrintJobStatus.parse(xml, printer: "Printer_With-Hyphen")
        #expect(jobs.map(\.id) == ["Printer_With-Hyphen-13", "Printer_With-Hyphen-12", "Printer_With-Hyphen-11"])
        #expect(jobs[0].title == "한글 문서.pdf")
        #expect(jobs[0].progress == 0.3)
        #expect(jobs[0].createdAt == Date(timeIntervalSince1970: 2000))
        #expect(jobs[1].createdAt == Date(timeIntervalSince1970: 1000))
        #expect(jobs[1].sheets == nil)
        #expect(jobs[1].progress == nil)
        #expect(jobs[2].state == .canceled)
        #expect(jobs[2].progressText.contains("0장"))
        #expect(!jobs[2].progressText.contains("100%"))
    }

    @Test("잘못된 응답을 빈 대기열이나 완료로 오인하지 않는다")
    func invalidAndMissingCounters() throws {
        #expect(!PrintJobStatus.isValidResponse("connection refused"))
        #expect(!PrintJobStatus.isValidResponse(try response([], success: false)))
        #expect(PrintJobStatus.parse("garbage", printer: "P").isEmpty)
        let xml = try response([["job-id": 1, "job-state": 8,
                                 "job-impressions": 8, "job-impressions-completed": 2,
                                 "job-media-sheets": -1]])
        let job = try #require(PrintJobStatus.parse(xml, printer: "P").first)
        #expect(job.sheets == nil)
        #expect(job.progress == 0.25)
        #expect(job.state.isTerminal)
        #expect(job.progressText == "서버 처리 2 / 8면")
        var missing = PrintJobStatus(id: "P-2")
        #expect(missing.progress == nil)
        missing.sheets = 0
        missing.sheetsCompleted = 5
        #expect(missing.progress == nil)
    }

    @Test("진행 조회와 완료 조회 사이에 끝난 작업은 최신 완료 보고를 우선한다")
    func completionBetweenQueries() throws {
        let xml = try response([
            ["job-id": 43, "job-state": 5, "job-media-sheets-completed": 20],
            ["job-id": 43, "job-state": 9, "job-media-sheets-completed": 21]
        ])
        let jobs = PrintJobStatus.parse(xml, printer: "P")
        #expect(jobs.count == 1)
        #expect(jobs.first?.state == .completed)
        #expect(jobs.first?.sheetsCompleted == 21)
    }

    @Test("진행 50건이 있어도 완료 내역이 잘려 사라지지 않는다")
    func completionNotTruncatedByActiveJobs() throws {
        var rows: [[String: Any]] = (1...50).map { ["job-id": $0, "job-state": 3] }
        rows.append(["job-id": 51, "job-state": 9])
        let jobs = PrintJobStatus.parse(try response(rows), printer: "P")
        #expect(jobs.count == 51)
        #expect(jobs.last?.id == "P-51")
        #expect(jobs.last?.state == .completed)
    }

    @Test("미지원 장수 0 대신 제공된 면수 진행을 보여 준다")
    func meaningfulProgressCounter() {
        let job = PrintJobStatus(id: "P-1", sheets: 0, sheetsCompleted: 0,
                                 impressions: 10, impressionsCompleted: 4)
        #expect(job.progress == 0.4)
        #expect(job.progressText == "서버 처리 4 / 10면")
    }

    @Test("실제 출력 확인은 서버 상태를 바꾸지 않고 저장·되돌리며 재사용된 번호에 적용하지 않는다")
    @MainActor func localOutputReceipt() throws {
        let suite = "print-receipts-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appending(path: suite)
        let store = HomeServerStore(directory: directory)
        let model = PrintModel(store: store, defaults: defaults)
        func snapshot(_ created: Int, state: Int = 5) throws -> PrinterLink.Reply {
            .init(output: "@@PRINTERS@@\nprinter P is idle. enabled since today\n@@JOBS@@\n" +
                  (try response([["job-id": 43, "job-state": state, "time-at-creation": created]])) +
                  "\n@@JOBS_END@@\n", host: "test-host")
        }
        model.apply(try snapshot(1000))
        #expect(model.activeJobs.count == 1)
        model.confirmOutput("P-43")
        #expect(model.isOutputConfirmed("P-43"))
        #expect(model.activeJobs.isEmpty)
        #expect(model.historyJobs.count == 1)
        #expect(model.printJobs.first?.state == .processing)
        let reopened = PrintModel(store: store, defaults: defaults)
        reopened.apply(try snapshot(1000))
        #expect(reopened.isOutputConfirmed("P-43"))
        reopened.apply(try snapshot(2000))
        #expect(!reopened.isOutputConfirmed("P-43"))
        #expect(reopened.activeJobs.count == 1)
        reopened.confirmOutput("P-43")
        reopened.undoOutputConfirmation("P-43")
        #expect(!reopened.isOutputConfirmed("P-43"))
        reopened.apply(try snapshot(2000, state: 8))
        reopened.confirmOutput("P-43")
        #expect(!reopened.isOutputConfirmed("P-43"))
    }

    @Test("큐와 완료 기록에 없는 문서를 계속 인쇄 대기로 표시하지 않는다")
    @MainActor func missingJobIsUncertain() throws {
        let suite = "print-missing-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = PrintModel(defaults: defaults)
        var document = PrintModel.Document(source: URL(fileURLWithPath: "/tmp/example.pdf"))
        document.state = .sent("P-99")
        model.apply(.init(output: "@@JOBS@@\n" + (try response([])) + "\n@@JOBS_END@@\n", host: "test-host"))
        #expect(model.statusText(for: document) == "현재 큐에 없음 · 완료 기록을 확인할 수 없습니다")
        #expect(!model.isFinished(document))
    }

    @Test("재급지할 스택 순서의 실제 앞뒤 면이 홀수·여러 부·역순에서도 짝을 이룬다")
    func visualSheetPairs() {
        for faces in [1, 2, 5, 6, 11] {
            for copies in [1, 3] {
                let plan = DuplexSheetPlan(faces: faces, copies: copies)
                for reverse in [false, true] {
                    let fronts = ManualDuplex.pages(count: faces, copies: copies, backs: false, reverse: reverse)
                    let backs = ManualDuplex.pages(count: faces, copies: copies, backs: true, reverse: reverse)
                    #expect(plan.count == fronts.count)
                    for index in 0..<plan.count {
                        #expect(plan.front(at: index, reverse: reverse) == fronts[index])
                        #expect(plan.back(at: index, reverse: reverse) == backs[index])
                    }
                    #expect(plan.front(at: -1, reverse: reverse) == nil)
                    #expect(plan.front(at: plan.count, reverse: reverse) == nil)
                }
            }
        }
        #expect(DuplexSheetPlan(faces: 0, copies: 1).count == 0)
    }

    @Test("조회는 읽기 전용이고 진행·완료 내역을 각각 50건으로 제한한다")
    func boundedReadOnlyRequest() {
        #expect(PrintJobStatus.request.contains("which-jobs not-completed"))
        #expect(PrintJobStatus.request.contains("which-jobs completed"))
        #expect(PrintJobStatus.request.components(separatedBy: "ATTR integer limit 50").count == 3)
        #expect(!PrintJobStatus.request.contains("Print-Job"))
        #expect(PrintCommand.inspect(printer: "P").contains("ipptool -T 8 -X"))
    }
}
