import Foundation
import Testing
@testable import SeoulLocalAgent

/// No real SSH or printer requests; interrupted uploads deliberately leave a partial job.
private actor SimulatedPrintServer {
    var uploads = 0
    var cancellations: [String] = []
    var titles: [Int: String] = [:]
    var states: [Int: Int] = [:]

    func run(_ request: PrintTransport.Request) async throws -> PrinterLink.Reply {
        if request.file != nil {
            uploads += 1
            let number = uploads
            let pattern = #"\[SLA:[0-9A-F-]{36}\]"#
            let token = request.command.range(of: pattern, options: .regularExpression).map { String(request.command[$0]) } ?? ""
            titles[number] = "Simulated paper \(token)"
            states[number] = 5
            if number == 1 { try await Task.sleep(for: .seconds(30)) }
            states[number] = 9
            return .init(output: "request id is P-\(number) (1 file(s))", host: "test")
        }
        if request.command.hasPrefix("cancel ") {
            let id = request.command.replacingOccurrences(of: "cancel '", with: "").replacingOccurrences(of: "'", with: "")
            cancellations.append(id)
            if let number = Int(id.split(separator: "-").last ?? "") { states[number] = 7 }
            return .init(output: "", host: "test")
        }
        let rows: [[String: Any]] = states.sorted(by: { $0.key < $1.key }).map { number, state in
            ["job-id": number, "job-state": state, "job-name": titles[number] ?? "", "time-at-creation": 1000 + number]
        }
        let data = try PropertyListSerialization.data(fromPropertyList: [
            "Tests": [["Successful": true, "ResponseAttributes": rows]]
        ], format: .xml, options: 0)
        return .init(output: "@@PRINTERS@@\nprinter P is idle. enabled since today\n@@JOBS@@\n" +
                     String(decoding: data, as: UTF8.self) + "\n@@JOBS_END@@\n", host: "test")
    }
    func seedQueuedJob() { states[99] = 3; titles[99] = "Existing queued paper" }
    func snapshot() -> (Int, [String]) { (uploads, cancellations) }
}

@Suite("파일별 인쇄 취소")
struct PrintCancellationTests {
    @Test("전송 중인 앞 파일만 취소해도 뒤 파일은 계속 보낸다 / 뒤 파일만 미리 취소한다", arguments: [false, true])
    @MainActor func independentCancellation(skipSecond: Bool) async throws {
        let source = try PrintingTests.makePDF(pages: 1)
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let directory = FileManager.default.temporaryDirectory.appending(path: "print-cancel-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HomeServerStore(directory: directory)
        var server = HomeServer()
        server.host = "test.invalid"
        server.user = "test"
        try store.save(server)
        let defaultsName = "print-cancel-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let simulated = SimulatedPrintServer()
        let model = PrintModel(store: store, defaults: defaults, transportOverride: { try await simulated.run($0) })
        defer { model.clear() }
        model.add([source])
        model.add([source])
        for _ in 0..<300 {
            if model.documents.allSatisfy({ $0.composed != nil }) && !model.isPreparingPreviews { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await model.refresh()
        #expect(model.canPrint)
        let first = model.documents[0].id
        let second = model.documents[1].id
        model.printAll()
        for _ in 0..<300 {
            if await simulated.snapshot().0 == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        // Server jobs stay individually cancellable while a different file uploads.
        await simulated.seedQueuedJob()
        model.cancel(.init(id: "P-99", owner: "test", bytes: 0, submitted: ""))
        for _ in 0..<300 {
            if await simulated.snapshot().1.contains("P-99") { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.isSending)
        if skipSecond { model.cancelDocument(second) }
        model.cancelDocument(first)
        for _ in 0..<300 {
            if !model.isSending { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!model.isSending)
        let (uploads, cancellations) = await simulated.snapshot()
        #expect(uploads == (skipSecond ? 1 : 2))
        #expect(cancellations == ["P-99", "P-1"])
        if case .canceled = model.documents[0].state {} else { Issue.record("앞 작업 취소 상태 누락") }
        if skipSecond {
            if case .canceled = model.documents[1].state {} else { Issue.record("대기 작업 취소 상태 누락") }
        } else {
            #expect(model.documents[1].isPrinted)
        }
    }

    @Test("30쪽 확인을 취소하면 전송하지 않고 설정이 바뀌면 다시 확인한다")
    @MainActor func confirmationBeforeAnyUpload() async throws {
        let source = try PrintingTests.makePDF(pages: 30)
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let directory = FileManager.default.temporaryDirectory.appending(path: "print-confirm-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HomeServerStore(directory: directory)
        var server = HomeServer()
        server.host = "test.invalid"
        server.user = "test"
        try store.save(server)
        let suite = "print-confirm-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let simulated = SimulatedPrintServer()
        let model = PrintModel(store: store, defaults: defaults, transportOverride: { try await simulated.run($0) })
        defer { model.clear() }
        model.add([source])
        for _ in 0..<300 {
            if model.documents.first?.composed != nil && !model.isPreparingPreviews { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await model.refresh()
        model.printAll()
        #expect(model.largePrintConfirmation?.message.contains("최종 30쪽") == true)
        #expect(!model.isSending)
        #expect(await simulated.snapshot().0 == 0)
        let id = try #require(model.documents.first?.id)
        var options = model.documents[0].printOptions
        options.copies = 2
        model.setOptions(options, for: id)
        model.confirmLargePrint()
        #expect(model.largePrintConfirmation?.options.first?.copies == 2)
        #expect(!model.isSending)
        model.largePrintConfirmation = nil
        #expect(await simulated.snapshot().0 == 0)
    }

    @Test("중단 작업의 무작위 표식과 정확히 일치하는 서버 작업만 취소 대상으로 고른다")
    func exactOwnership() {
        let token = UUID()
        let own = PrintJobStatus(id: "P-1", title: PrintCommand.title(for: "paper.pdf", token: token))
        let other = PrintJobStatus(id: "P-2", title: PrintCommand.title(for: "paper.pdf", token: UUID()))
        let external = PrintJobStatus(id: "P-3", title: "paper.pdf")
        #expect(PrintCommand.owns(own, tokens: [token]))
        #expect(!PrintCommand.owns(other, tokens: [token]))
        #expect(!PrintCommand.owns(external, tokens: [token]))
        #expect(PrintCommand.displayTitle(own.title) == "paper.pdf")
    }
}
