import SwiftUI
import AppKit
import Combine
import PhotosUI
import UniformTypeIdentifiers

// MARK: - 모델

/// 프린트 탭이 들고 있는 상태 전부.
///
/// 서버가 진실의 원본이다. 프린터가 대기 중인지, 어떤 용지를 물릴 수 있는지, 큐에 무엇이
/// 남아 있는지는 전부 방금 `lpstat`이 말해 준 것이고, 이 타입은 그것을 되비춘다.
@MainActor
final class PrintModel: ObservableObject {
    struct Document: Identifiable, Sendable {
        enum State: Equatable, Sendable {
            case preparing
            case ready
            case sending(Double)
            /// 서버 큐에 들어갔다. 아직 종이는 나오지 않았다.
            case sent(String)
            case awaitingBacks(String)
            /// 큐에서 사라졌다 — 서버가 프린터로 다 보냈다.
            ///
            /// **종이가 나왔다는 뜻은 아니다.** CUPS가 아는 것은 자기가 데이터를 다
            /// 넘겼다는 것까지이고, 그 뒤는 프린터가 상태를 되돌려 줄 때만 알 수 있다.
            /// 집 프린터(Samsung C48x)는 되돌려 주지 않는다 — 트레이가 비어 있어도 작업은
            /// 그대로 완료로 처리되고 프린터가 데이터를 물고 기다린다. 그래서 이 상태의
            /// 이름은 "인쇄 완료"가 아니다.
            case printed(String)
            case failed(String)
            case canceled(String?)
        }

        let id = UUID()
        let source: URL
        var state: State = .preparing
        var printOptions = PrintOptions()
        var pageRange: String {
            get { printOptions.pageRange }
            set { printOptions.pageRange = newValue }
        }
        var preparationID = UUID()
        var manualFrontJob: String?
        var manualPrinter: String?
        var manualReverse = true
        var manualRotate = false
        var manualBlankFaceUp = true
        var submittedJobs: [String] = []
        var submissionTokens: Set<UUID> = []
        var pageCount = 0
        var bytes = 0
        var note = ""
        var pdf: URL?
        var isTemporary = false
        /// 실제로 서버로 갈 파일. 쪽 범위와 모아찍기가 이미 적용되어 있다.
        var composed: PrintComposition.Composed?
        /// 그 파일이 어떤 설정으로 만들어졌는가. 설정이 바뀌면 다시 만든다.
        var previewSignature = ""
        /// 첫 장을 작게 그린 것. 목록에서 무엇을 보내는지 눈으로 확인하는 자리다.
        var thumbnail: CGImage?
        /// 나올 종이의 면 수(매수·양면 전). 아직 만들지 않았으면 쪽수로 짐작한다.
        var imposedSides: Int?

        var isReady: Bool { state == .ready }
        var isSent: Bool { if case .sent = state { true } else { false } }
        var isPrinted: Bool { if case .printed = state { true } else { false } }
        /// 서버 큐에서 이 문서를 가리키는 작업 번호.
        var jobID: String? {
            switch state {
            case .sent(let job), .printed(let job), .awaitingBacks(let job): job
            case .canceled(let job): job
            default: nil
            }
        }

        var statusText: String {
            switch state {
            case .preparing: "준비 중…"
            case .ready: "인쇄 준비 · " + note
            case .awaitingBacks: "앞면을 보냈습니다 · 출력 후 종이를 다시 넣어 주세요"
            case .sending(let fraction): fraction > 0 ? "보내는 중 \(Int(fraction * 100))%" : "보내는 중"
            case .sent(let job): "서버 접수 · 상태 확인 중 · \(job)"
            case .printed(let job): "프린터로 다 보냈습니다 · \(job)"
            case .failed(let message): message
            case .canceled: "취소됨 · 이미 나온 종이는 회수할 수 없습니다"
            }
        }
    }

    struct PreviewTarget: Identifiable, Equatable {
        let id: UUID
    }

    struct LargePrintConfirmation: Identifiable {
        let id = UUID()
        let onlyID: UUID?
        let documentIDs: [UUID]
        let options: [PrintOptions]
        let printer: String
        let message: String
    }
    @Published var largePrintConfirmation: LargePrintConfirmation?

    static func largePrintMessage(for documents: [Document]) -> String? {
        let large = documents.filter { ($0.composed?.contentPages ?? 0) >= 30 }
        guard !large.isEmpty else { return nil }
        return large.map { document in
            let count = document.composed?.contentPages ?? 0
            let references = document.printOptions.excludeReferences
                ? (document.composed?.referencesSummary ?? "논문 뒷부분·참고문헌 제외 상태 확인 필요") : "전체 내용 포함 · 참고문헌·부록 포함"
            return "\(document.source.lastPathComponent)\n최종 \(count)쪽 · \(document.printOptions.copies)부\n\(references)"
        }.joined(separator: "\n\n") + "\n\n자동 제외와 쪽 범위를 적용한 뒤에도 PDF당 30쪽 이상입니다. 이 설정으로 인쇄할까요?"
    }

    func confirmLargePrint() {
        guard let confirmation = largePrintConfirmation else { return }
        largePrintConfirmation = nil
        beginPrint(only: confirmation.onlyID, confirmation: confirmation)
    }

    enum Status: Equatable {
        case idle
        case checking
        case ready
        case failed(String)
    }

    @Published private(set) var documents: [Document] = []
    @Published private(set) var printers: [RemotePrinter] = []
    @Published private(set) var capabilities = PrinterCapabilities()
    @Published private(set) var queue: [PrintQueueEntry] = []
    @Published private(set) var printJobs: [PrintJobStatus] = []
    @Published private(set) var jobsAvailable = false
    @Published private var outputReceipts: [String: Double] = [:]
    @Published var monitorsPrintActivity = true
    @Published private(set) var status: Status = .idle
    @Published private(set) var isSending = false
    @Published private(set) var scheduledDocuments: Set<UUID> = []
    @Published private(set) var cancellationRequests: Set<UUID> = []
    @Published private(set) var cancelingJobs: Set<String> = []
    private var transferTask: Task<PrinterLink.Reply, Error>?
    private var transferDocument: UUID?
    /// 크게 열어 둔 미리보기. 시트 하나를 띄우는 데 쓴다.
    @Published var previewing: PreviewTarget?
    struct ManualGuideTarget: Identifiable {
        let id = UUID()
        let documentID: UUID?
    }
    @Published var manualGuidance: ManualGuideTarget?
    /// 보낸 직후 잠깐 지켜보는 중인가. 종이가 없으면 그 사실은 **작업이 시작된 뒤에야**
    /// 서버에 나타나므로, 보내고 한 번 새로고침하는 것만으로는 알 수 없다.
    @Published private(set) var isWatching = false
    /// 마지막으로 실제로 대답한 주소. 집 안인지 밖인지를 화면이 말할 수 있게 한다.
    @Published private(set) var lastHost = ""
    @Published private(set) var lastCheckedAt: Date?
    /// 서버에 ghostscript가 있는가. 없으면 흑백 스위치를 걸지 않는다 — 이 프린터의 PPD에는
    /// 컬러 항목이 없어서, 흑백은 문서 자체를 바꾸는 방법으로만 가능하다.
    @Published private(set) var grayscaleAvailable = false
    @Published var errorMessage: String?

    @Published var selectedPrinter: String {
        didSet {
            guard selectedPrinter != oldValue else { return }
            defaults.set(selectedPrinter, forKey: Self.printerKey)
            // 서버의 대답을 받아 적는 중에 고른 값이 바뀐 것이라면 다시 물어볼 것이 없다.
            // 그 왕복은 집 밖에서 그대로 데이터 요금이 된다.
            guard !isApplying else { return }
            printJobs = []
            jobsAvailable = false
            Task { await refresh() }
        }
    }

    @Published var options: PrintOptions {
        didSet {
            guard options != oldValue else { return }
            saveOptions()
            if !isApplying, oldValue.sides != options.sides, options.sides == .manualDuplex {
                showManualGuide()
            }

        }
    }

    /// 서버의 대답을 받아 적는 동안 참. 그때의 값 변경은 사람이 고른 것이 아니다.
    private var isApplying = false

    private static let printerKey = "printSelectedPrinter"
    private static let optionsKey = "printOptions"

    private let defaults: UserDefaults
    private let transportOverride: PrintTransport.Override?
    private let store: HomeServerStore
    private var server: HomeServer
    private var refreshTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var previewGeneration = UUID()
    private var watchTask: Task<Void, Never>?
    private var sendTask: Task<Void, Never>?
    private var prepareTask: Task<Void, Never>?
    /// `applicationWillTerminate`에서 닿기 위한 참조. 만들어 둔 임시 PDF를 치운다.
    private(set) static weak var current: PrintModel?

    /// 설정 화면이 직접 고치는 사본.
    ///
    /// `server`는 실제로 명령을 보낼 때 쓰는 값이고 이쪽은 사람이 타이핑하는 중인 값이다.
    /// 둘을 가르지 않으면 주소를 한 글자 지운 순간 그 상태로 접속을 시도하게 된다.
    @Published var serverDraft = HomeServer()

    /// 이 앱 전용 SSH 열쇠. 앱은 `~/.ssh`를 읽지 않으므로, 터미널에서 되는 접속이
    /// 여기서는 되지 않는다. 사용자가 이 열쇠를 서버에 한 번 등록해야 한다.
    let serverKey = HomeServerKey()

    init(store: HomeServerStore = HomeServerStore(), defaults: UserDefaults = .standard,
         transportOverride: PrintTransport.Override? = nil) {
        self.transportOverride = transportOverride
        self.defaults = defaults
        self.store = store
        server = store.load()
        serverDraft = server
        selectedPrinter = defaults.string(forKey: Self.printerKey) ?? ""
        if let data = defaults.data(forKey: Self.optionsKey),
           let saved = try? JSONDecoder().decode(PrintOptions.self, from: data) {
            var defaults = saved
            defaults.pageRange = ""
            options = defaults
        } else {
            options = PrintOptions()
        }
        outputReceipts = defaults.dictionary(forKey: "printOutputReceipts") as? [String: Double] ?? [:]
        Self.current = self
    }

    private var defaultOptions: PrintOptions {
        var defaults = options
        defaults.pageRange = ""
        return defaults
    }

    func options(for document: Document) -> PrintOptions { document.printOptions }

    func setOptions(_ value: PrintOptions, for id: UUID) {
        guard !isSending, let index = documents.firstIndex(where: { $0.id == id }),
              !documents[index].isSent, !documents[index].isPrinted,
              documents[index].manualFrontJob == nil else { return }
        let old = documents[index].printOptions
        guard old != value else { return }
        documents[index].printOptions = value
        if old.sides != value.sides {
            if value.sides == .manualDuplex, manualGuidance == nil {
                showManualGuide(for: id)
            } else if value.sides != .manualDuplex, manualGuidance?.documentID == id {
                manualGuidance = nil
            }
        }
        if old.previewSignature != value.previewSignature {
            discardComposed(id)
            documents[index].composed = nil
            documents[index].thumbnail = nil
            documents[index].imposedSides = nil
            documents[index].previewSignature = ""
            if documents[index].pdf != nil { documents[index].state = .ready }
            if old.paper != value.paper && (documents[index].isTemporary || documents[index].pdf == nil) {
                if documents[index].isTemporary, let pdf = documents[index].pdf {
                    try? FileManager.default.removeItem(at: pdf)
                }
                documents[index].pdf = nil
                documents[index].state = .preparing
                prepare([id])
            }
            refreshPreviews(restart: true)
        } else if old.grayscale != value.grayscale {
            // 서버로 갈 파일은 그대로다. 목록의 작은 그림만 흑백·컬러로 다시 그린다.
            refreshThumbnail(id)
        }
    }

    /// 만들어 둔 파일은 두고 첫 장 그림만 지금 설정의 흑백·컬러로 다시 그린다.
    private func refreshThumbnail(_ id: UUID) {
        guard let document = documents.first(where: { $0.id == id }), let url = document.composed?.url else { return }
        let grayscale = document.printOptions.grayscale
        Task { [weak self] in
            let thumbnail = await Task.detached(priority: .utility) {
                PrintPreviewRenderer.render(url, sheet: 0, grayscale: grayscale, maxPixel: 240)
            }.value
            guard let self, let index = self.documents.firstIndex(where: { $0.id == id }),
                  self.documents[index].composed?.url == url,
                  self.documents[index].printOptions.grayscale == grayscale else { return }
            self.documents[index].thumbnail = thumbnail
        }
    }

    func showManualGuide(for id: UUID? = nil) {
        guard id == nil || documents.contains(where: { $0.id == id }) else { return }
        manualGuidance = ManualGuideTarget(documentID: id)
    }

    func setManualFeed(for id: UUID, reverse: Bool, rotate: Bool, blankFaceUp: Bool) {
        guard !isSending, let index = documents.firstIndex(where: { $0.id == id }) else { return }
        documents[index].manualReverse = reverse
        documents[index].manualRotate = rotate
        documents[index].manualBlankFaceUp = blankFaceUp
    }

    func printJob(for document: Document) -> PrintJobStatus? {
        guard let id = document.jobID else { return nil }
        return printJobs.first { $0.id == id }
    }

    private func receiptKey(_ id: String) -> String {
        let target = server.sanitised()
        return "\(target.user)@\(target.host):\(target.sshPort)/\(id)"
    }

    func isOutputConfirmed(_ id: String) -> Bool {
        guard let created = outputReceipts[receiptKey(id)] else { return false }
        guard let date = printJobs.first(where: { $0.id == id })?.createdAt else { return true }
        return created == date.timeIntervalSince1970
    }

    /// A local receipt only; never cancels, resubmits or changes the server job.
    func confirmOutput(_ id: String) {
        guard !documents.contains(where: { $0.manualFrontJob == id }),
              !printJobs.contains(where: { $0.id == id && ($0.state == .canceled || $0.state == .aborted) }),
              printJobs.contains(where: { $0.id == id }) || documents.contains(where: { $0.jobID == id }) else { return }
        outputReceipts[receiptKey(id)] = printJobs.first(where: { $0.id == id })?.createdAt?.timeIntervalSince1970 ?? 0
        defaults.set(outputReceipts, forKey: "printOutputReceipts")
    }

    func undoOutputConfirmation(_ id: String) {
        outputReceipts.removeValue(forKey: receiptKey(id))
        defaults.set(outputReceipts, forKey: "printOutputReceipts")
    }

    func isFinished(_ document: Document) -> Bool {
        if case .canceled = document.state { return true }
        return document.isPrinted || (document.manualFrontJob == nil && document.jobID.map(isOutputConfirmed) == true)
    }

    var currentDocuments: [Document] { documents.filter { !isFinished($0) } }
    var activeJobs: [PrintJobStatus] { printJobs.filter { !$0.state.isTerminal && !isOutputConfirmed($0.id) } }
    var historyJobs: [PrintJobStatus] { printJobs.filter { $0.state.isTerminal || isOutputConfirmed($0.id) } }

    func progressText(for document: Document, report: PrintJobStatus) -> String {
        if (report.sheets ?? 0) > 0 || document.imposedSides == nil { return report.progressText }
        if let done = report.sheetsCompleted, done > 0 || report.impressionsCompleted == nil {
            return "서버 처리 \(done)장 · 예상 전체 \(sheetCount(of: document))장"
        }
        return report.progressText
    }

    func statusText(for document: Document) -> String {
        if cancellationRequests.contains(document.id), !isFinished(document) {
            if case .failed(let message) = document.state { return message }
            return "취소 처리 중…"
        }
        if scheduledDocuments.contains(document.id), document.isReady { return "전송 대기 · 앞 파일이 끝나면 보냅니다" }
        if let id = document.jobID, isOutputConfirmed(id), document.manualFrontJob == nil { return "출력물 확인 완료 · " + id }
        if let report = printJob(for: document) {
            if document.manualFrontJob != nil {
                return report.state == .completed ? "앞면 서버 처리 완료 · 실제 출력 후 재급지하세요" : "앞면 · " + report.state.title
            }
            if document.isSent || document.isPrinted { return report.state.title + " · " + report.id }
        }
        if document.isSent, jobsAvailable, !queue.contains(where: { $0.id == document.jobID }) {
            return "현재 큐에 없음 · 완료 기록을 확인할 수 없습니다"
        }
        return document.statusText
    }

    func title(for job: PrintJobStatus) -> String {
        if let document = documents.first(where: { $0.submittedJobs.contains(job.id) }) {
            let pass = document.printOptions.sides == .manualDuplex
                ? (document.submittedJobs.first == job.id ? " · 앞면" : " · 뒷면") : ""
            return document.source.lastPathComponent + pass
        }
        return job.title.isEmpty ? job.id : PrintCommand.displayTitle(job.title)
    }

    /// Runs only while the print workspace is mounted; no idle/background polling.
    func observePrintActivity() async {
        if status != .checking && !isSending { await refresh() }
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            let active = !queue.isEmpty || printJobs.contains { !$0.state.isTerminal }
                || documents.contains { $0.isSent || $0.manualFrontJob != nil }
            if monitorsPrintActivity && (active || lastCheckedAt.map { Date().timeIntervalSince($0) >= 30 } != false) && status != .checking && !isSending {
                await refresh()
            }
        }
    }

    func setPageRange(_ range: String, for id: UUID) {
        guard let document = documents.first(where: { $0.id == id }) else { return }
        var value = options(for: document)
        value.pageRange = range
        setOptions(value, for: id)
    }

    func addManualDuplexTest() {
        guard !isSending, !documents.contains(where: { $0.manualFrontJob != nil }) else { return }
        do {
            let url = try ManualDuplex.calibration()
            var value = PrintOptions()
            value.sides = .manualDuplex
            let document = Document(source: url, printOptions: value)
            documents.append(document)
            prepare([document.id])
            showManualGuide(for: document.id)
        } catch { errorMessage = error.localizedDescription }
    }

    func applyDefaultsToAll() {
        for document in documents {
            var value = defaultOptions
            value.pageRange = document.pageRange
            setOptions(value, for: document.id)
        }
    }

    private func saveOptions() {
        guard let data = try? JSONEncoder().encode(defaultOptions) else { return }
        defaults.set(data, forKey: Self.optionsKey)
    }

    // MARK: 서버

    var isConfigured: Bool { server.sanitised().isConfigured }

    /// 고칠 때마다 저장한다. 파일 하나뿐이라 값이 싸고, 미뤄 두면 앱이 끝날 때
    /// 마지막 변경이 사라진다 — 설정 창에는 `onDisappear`가 오지 않는다.
    func saveServerDraft() {
        let value = serverDraft.sanitised()
        try? store.save(value)
        server = value
    }

    /// 서버에 이 앱의 공개키를 등록하는 명령. 열쇠가 없으면 먼저 만든다.
    func authorizationCommand() -> String {
        try? serverKey.ensureExists()
        return serverKey.authorizationCommand(for: serverDraft.sanitised())
    }

    /// 지금 어느 길로 붙어 있는가. 이 맥은 집에도 있고 밖에도 있으므로, 붙었다는 사실만으로는
    /// 부족하다 — 밖에서 붙어 있다면 지금 보내는 것이 모바일 데이터일 수 있다.
    var routeText: String {
        guard !lastHost.isEmpty else { return "" }
        let server = server.sanitised()
        if lastHost == server.host { return "집 주소 · \(lastHost)" }
        if lastHost == server.alternateHost { return "집 밖에서 쓰는 주소 · \(lastHost)" }
        return lastHost
    }

    var isOutsideHome: Bool {
        let server = server.sanitised()
        return !lastHost.isEmpty && lastHost == server.alternateHost && lastHost != server.host
    }

    var printer: RemotePrinter? {
        printers.first { $0.name == selectedPrinter } ?? printers.first { $0.isDefault } ?? printers.first
    }

    private var link: PrintTransport { PrintTransport(printer: PrinterLink(server: server), override: transportOverride) }

    /// 화면이 열릴 때와 새로고침 버튼에서만 부른다. 저절로 도는 폴링은 두지 않는다 —
    /// 밖에서 쓸 때 배경에서 계속 서버를 두드리는 것은 데이터를 쓰는 일이다.
    func refresh() async {
        refreshTask?.cancel()
        server = store.load()
        guard isConfigured else {
            status = .failed("집 서버 주소가 설정되어 있지 않습니다.")
            return
        }
        status = .checking
        let target = selectedPrinter
        let link = link
        let task = Task { [weak self] in
            do {
                let reply = try await link.run(PrintCommand.inspect(printer: target), timeout: 25)
                guard !Task.isCancelled else { return }
                self?.apply(reply)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self?.failed(error)
            }
        }
        refreshTask = task
        await task.value
    }

    func apply(_ reply: PrinterLink.Reply) {
        isApplying = true
        defer { isApplying = false }
        lastHost = reply.host
        lastCheckedAt = Date()
        let sections = Self.split(reply.output)
        let facts = CUPSOutput.ippFacts(sections["IPP"] ?? "")
        var capabilities = CUPSOutput.capabilities(sections["OPTIONS"] ?? "")
        capabilities.sidesSupported = facts.sidesSupported
        capabilities.colorModesSupported = facts.colorModesSupported
        capabilities.mediaReady = facts.mediaReady
        self.capabilities = capabilities
        queue = CUPSOutput.queue(sections["QUEUE"] ?? "")
        grayscaleAvailable = capabilities.supportsMonochrome
        // 상태 사유는 두 곳에서 온다. `lpstat`의 `Alerts:`와 IPP의 `printer-state-reasons`는
        // 같은 것을 말하지만 한쪽만 채워질 때가 있어 합쳐 둔다.
        let reasons = Array(Set(CUPSOutput.alerts(sections["ALERTS"] ?? "") + facts.stateReasons)).sorted()
        let listed = CUPSOutput.printers(sections["PRINTERS"] ?? "")
        // 서버는 고른 프린터, 아직 고르지 않았으면 기본 프린터 하나만 물어봤다. 그 답을 그
        // 프린터에만 붙인다 — 예전에는 고르기 전이면 모든 프린터에 같은 경고가 붙었다.
        let reasonsBelongTo = selectedPrinter.isEmpty ? listed.first(where: \.isDefault)?.name : selectedPrinter
        printers = listed.map { printer in
            var printer = printer
            if printer.name == reasonsBelongTo {
                printer.reasons = reasons
                printer.markerNames = facts.markerNames
                printer.markerLevels = facts.markerLevels
                if !facts.stateMessage.isEmpty { printer.reason = facts.stateMessage }
            }
            return printer
        }
        if selectedPrinter.isEmpty || !printers.contains(where: { $0.name == selectedPrinter }) {
            selectedPrinter = printer?.name ?? ""
        }
        let jobsOutput = sections["JOBS"] ?? ""
        jobsAvailable = PrintJobStatus.isValidResponse(jobsOutput)
        if jobsAvailable {
            printJobs = PrintJobStatus.parse(jobsOutput, printer: selectedPrinter)
        }
        // 프린터가 물릴 수 없는 용지가 설정에 남아 있으면 조용히 실패한다. 지금 고를 수 있는
        // 것으로 되돌린다.
        if !capabilities.pageSizes.contains(options.paper) {
            options.paper = capabilities.defaultPageSize
        }
        if !capabilities.supportsDuplex, options.sides != .oneSided, options.sides != .manualDuplex {
            options.sides = .oneSided
        }
        if !grayscaleAvailable, options.grayscale {
            options.grayscale = false
        }
        status = printers.isEmpty ? .failed(PrintError.noPrinter.localizedDescription) : .ready
        markFinishedJobs()
    }

    /// 명시적인 완료 응답으로만 서버 완료를 판정한다.
    ///
    /// 이것이 "출력 완료"를 말할 수 있는 유일하게 정직한 근거다. `lp`가 돌려준 작업 번호는
    /// **접수증**이지 영수증이 아니다 — 종이가 없으면 그 번호는 큐에 그대로 남아 있고,
    /// 그 상태에서 완료라고 적는 화면은 거짓말을 한다.
    private func markFinishedJobs() {
        for index in documents.indices {
            guard let id = documents[index].jobID,
                  documents[index].isSent || documents[index].manualFrontJob != nil,
                  let job = printJobs.first(where: { $0.id == id }), jobsAvailable else { continue }
            switch job.state {
            case .completed:
                if documents[index].isSent { documents[index].state = .printed(id) }
            case .canceled:
                documents[index].manualFrontJob = nil
                documents[index].manualPrinter = nil
                documents[index].state = .canceled(id)
            case .aborted:
                documents[index].manualFrontJob = nil
                documents[index].manualPrinter = nil
                documents[index].state = .failed("서버 작업이 실패했습니다 · \(id)")
            default: break
            }
        }
    }

    private func failed(_ error: Error) {
        status = .failed(error.localizedDescription)
    }

    private static func split(_ output: String) -> [String: String] {
        var sections: [String: String] = [:]
        var key = ""
        var lines: [String] = []
        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("@@"), line.hasSuffix("@@") {
                if !key.isEmpty { sections[key] = lines.joined(separator: "\n") }
                key = String(line.dropFirst(2).dropLast(2))
                lines = []
            } else {
                lines.append(String(line))
            }
        }
        if !key.isEmpty { sections[key] = lines.joined(separator: "\n") }
        return sections
    }

    // MARK: 문서

    func add(_ urls: [URL]) {
        // 폴더는 아는 형식만 골라 훑고, **직접 넣은 파일은 그대로 받는다.** 확장자가 낯설다는
        // 이유로 조용히 사라지면 사용자는 자기가 무엇을 잘못했는지 알 수 없다. 준비 단계가
        // 내용을 보고 판단하고, 정말 안 되는 것이면 그 파일 줄에 이유가 적힌다.
        var direct: [URL] = []
        var folders: [URL] = []
        for url in urls {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue { folders.append(url) } else { direct.append(url) }
        }
        let (walked, truncated) = folders.isEmpty
            ? ([URL](), false)
            : ToolWorkspace.expand(folders, accepting: PrintPreparation.acceptedExtensions)
        var seen = Set<String>()
        let files = (direct + walked).filter { seen.insert($0.standardizedFileURL.path).inserted }
        guard !files.isEmpty else {
            errorMessage = folders.isEmpty
                ? "보낼 수 있는 파일이 없습니다. \(PrintPreparation.dropHint)"
                : "그 폴더 안에서 보낼 수 있는 파일을 찾지 못했습니다."
            return
        }
        if truncated { errorMessage = "한 번에 500개까지만 받습니다. 나머지는 다시 넣어 주세요." }
        let added = files.map { Document(source: $0, printOptions: defaultOptions) }
        documents.append(contentsOf: added)
        prepare(added.map(\.id))
        if defaultOptions.sides == .manualDuplex, manualGuidance == nil, let first = added.first {
            showManualGuide(for: first.id)
        }
    }

    private func prepare(_ ids: [UUID]) {
        prepareTask = Task { [weak self] in
            guard let model = self else { return }
            for id in ids {
                guard !Task.isCancelled else { return }
                guard let index = model.documents.firstIndex(where: { $0.id == id }) else { continue }
                let source = model.documents[index].source
                let options = model.options(for: model.documents[index])
                let generation = UUID()
                model.documents[index].preparationID = generation
                do {
                    let prepared = try await PrintPreparation.prepare(source, paper: options.paper, rotation: .none)
                    guard let current = model.documents.first(where: { $0.id == id }), current.preparationID == generation else {
                        if prepared.isTemporary { try? FileManager.default.removeItem(at: prepared.pdf) }
                        continue
                    }
                    model.finishPreparing(id, with: prepared)
                } catch {
                    if model.documents.first(where: { $0.id == id })?.preparationID == generation {
                        model.failPreparing(id, message: error.localizedDescription)
                    }
                }
            }
        }
    }

    private func finishPreparing(_ id: UUID, with prepared: PreparedPrintDocument) {
        guard let index = documents.firstIndex(where: { $0.id == id }) else { return }
        documents[index].pdf = prepared.pdf
        documents[index].pageCount = prepared.pageCount
        documents[index].bytes = prepared.bytes
        documents[index].note = prepared.note
        documents[index].isTemporary = prepared.isTemporary
        if case .canceled = documents[index].state {} else { documents[index].state = .ready }
        refreshPreviews()
    }

    // MARK: 미리보기

    /// 설정이 바뀐 문서만 다시 만든다.
    ///
    /// 여기서 만든 파일이 **그대로 서버로 간다.** 화면이 보여 주는 것과 종이에 나오는 것을
    /// 같게 하는 방법은 그 둘을 같은 파일로 두는 것뿐이다.
    /// 설정과 어긋난 문서가 없어질 때까지 하나씩 다시 만든다.
    ///
    /// 대상을 미리 목록으로 굳히지 않고 매번 다시 찾는 이유가 있다. 파일 여러 개를 한꺼번에
    /// 넣으면 준비가 하나씩 끝나면서 이 함수도 그때마다 불리는데, 그때 돌던 작업을 취소하고
    /// 새 목록으로 다시 시작하면 앞의 것이 끝나기 전에 계속 엎어진다. 고리 하나가 남은 것을
    /// 마저 처리하게 두고, **설정이 바뀐 경우에만** 끊고 새로 시작한다.
    ///
    /// - Parameter restart: 사람이 설정을 바꿨다. 지금 만들던 것은 이미 낡았으므로 끊는다.
    private func refreshPreviews(restart: Bool = false) {
        if restart {
            previewTask?.cancel()
            previewTask = nil
        }
        guard previewTask == nil else { return }
        let generation = UUID()
        previewGeneration = generation
        previewTask = Task { [weak self] in
            guard let model = self else { return }
            while !Task.isCancelled {
                guard let stale = model.documents.first(where: {
                    $0.pdf != nil && $0.previewSignature != model.options(for: $0).previewSignature
                }) else { break }
                let options = model.options(for: stale)
                let signature = options.previewSignature
                let id = stale.id
                guard let pdf = stale.pdf else { break }
                model.discardComposed(id)
                let composed: PrintComposition.Composed
                do {
                    // Detached work does not hear this task's cancellation on its
                    // own; without the handler every superseded keystroke kept
                    // composing the whole document to the end.
                    let work = Task.detached(priority: .userInitiated) {
                        try PrintComposition.compose(pdf, options: options)
                    }
                    composed = try await withTaskCancellationHandler {
                        try await work.value
                    } onCancel: {
                        work.cancel()
                    }
                } catch {
                    guard !Task.isCancelled else { break }
                    // 실패한 문서에도 표를 남긴다. 남기지 않으면 이 고리가 같은 문서를
                    // 영원히 다시 시도한다.
                    model.finishPreview(id, composed: nil, signature: signature, thumbnail: nil)
                    model.failPreparing(id, message: error.localizedDescription)
                    continue
                }
                guard !Task.isCancelled else {
                    if composed.isTemporary { try? FileManager.default.removeItem(at: composed.url) }
                    break
                }
                let url = composed.url
                let grayscale = options.grayscale
                let thumbnail = await Task.detached(priority: .utility) {
                    PrintPreviewRenderer.render(url, sheet: 0, grayscale: grayscale, maxPixel: 240)
                }.value
                guard !Task.isCancelled else {
                    if composed.isTemporary { try? FileManager.default.removeItem(at: composed.url) }
                    break
                }
                model.finishPreview(id, composed: composed, signature: signature, thumbnail: thumbnail)
                // 그리는 사이에 흑백을 바꿨다면 그림만 다시 그린다.
                if model.documents.first(where: { $0.id == id })?.printOptions.grayscale != grayscale {
                    model.refreshThumbnail(id)
                }
            }
            if model.previewGeneration == generation { model.previewTask = nil }
        }
    }

    private func discardComposed(_ id: UUID) {
        guard let index = documents.firstIndex(where: { $0.id == id }),
              let composed = documents[index].composed, composed.isTemporary else { return }
        try? FileManager.default.removeItem(at: composed.url)
        documents[index].composed = nil
    }

    /// 미리보기 시트를 눌러야만 볼 수 있는 상태로 두지 않기 위한 실행 인자.
    ///
    /// `--calendar-expand`와 같은 자리다. 화면을 확인할 때 창을 앞으로
    /// 끌어와 마우스로 누르는 대신, 처음부터 그 상태로 뜨게 한다.
    private static let opensPreviewOnLaunch = CommandLine.arguments.contains("--print-open-preview")

    private func finishPreview(_ id: UUID, composed: PrintComposition.Composed?, signature: String, thumbnail: CGImage?) {
        guard let index = documents.firstIndex(where: { $0.id == id }),
              options(for: documents[index]).previewSignature == signature else {
            if let composed, composed.isTemporary { try? FileManager.default.removeItem(at: composed.url) }
            return
        }
        documents[index].composed = composed
        documents[index].previewSignature = signature
        documents[index].thumbnail = thumbnail
        documents[index].imposedSides = composed?.sheets
        guard composed != nil else { return }
        // 범위를 잘못 적어 실패했던 문서도 범위를 고치면 다시 보낼 수 있어야 한다.
        if case .failed = documents[index].state { documents[index].state = .ready }
        if Self.opensPreviewOnLaunch, previewing == nil { previewing = .init(id: id) }
    }

    /// 미리보기 시트가 그릴 한 장. 시트에서만 부르므로 캐시하지 않는다 — 넘길 때마다
    /// 그리는 편이, 200쪽짜리를 통째로 그려 두는 것보다 눈에 띄게 빠르고 가볍다.
    func previewImage(for id: UUID, sheet index: Int, maxPixel: CGFloat) async -> CGImage? {
        guard let document = documents.first(where: { $0.id == id }),
              let url = document.composed?.url else { return nil }
        let grayscale = options(for: document).grayscale
        return await Task.detached(priority: .userInitiated) {
            PrintPreviewRenderer.render(url, sheet: index, grayscale: grayscale, maxPixel: maxPixel)
        }.value
    }

    // MARK: 끝난 것

    var hasFinished: Bool { documents.contains { isFinished($0) } }

    /// 다 나온 것만 목록에서 뺀다. 실패한 것은 남는다 — 무엇이 안 됐는지 보여야 하고,
    /// 범위를 고쳐 다시 보낼 수도 있어야 한다.
    func clearFinished() {
        for document in documents where isFinished(document) {
            if let composed = document.composed, composed.isTemporary {
                try? FileManager.default.removeItem(at: composed.url)
            }
            if document.isTemporary, let pdf = document.pdf { try? FileManager.default.removeItem(at: pdf) }
        }
        let finished = Set(documents.filter { isFinished($0) }.map(\.id))
        documents.removeAll { finished.contains($0.id) }
    }

    /// 이 문서가 실제로 낼 종이 수. 미리보기를 만들어 두었으면 짐작이 아니라 사실이다.
    func sheetCount(of document: Document) -> Int {
        if let sides = document.imposedSides { return options(for: document).sheets(forImposedSides: sides) }
        return options(for: document).sheets(forPages: PrintComposition.selectedPages(count: document.pageCount, range: document.pageRange).count)
    }

    private func failPreparing(_ id: UUID, message: String) {
        guard let index = documents.firstIndex(where: { $0.id == id }) else { return }
        documents[index].state = .failed(message)
    }

    func remove(_ document: Document) {
        guard !isSending else { return }
        discardComposed(document.id)
        if document.isTemporary, let pdf = document.pdf { try? FileManager.default.removeItem(at: pdf) }
        if previewing?.id == document.id { previewing = nil }
        if manualGuidance?.documentID == document.id { manualGuidance = nil }
        documents.removeAll { $0.id == document.id }
    }

    func clear() {
        guard !isSending else { return }
        manualGuidance = nil
        previewing = nil
        for document in documents {
            if let composed = document.composed, composed.isTemporary {
                try? FileManager.default.removeItem(at: composed.url)
            }
            if document.isTemporary, let pdf = document.pdf { try? FileManager.default.removeItem(at: pdf) }
        }
        documents.removeAll()
    }

    /// 앱이 끝날 때. 만들어 둔 임시 PDF를 남기지 않는다.
    nonisolated static func cleanUpOnQuit() {
        guard let directory = try? ToolWorkspace.directory("Print") else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: 보내기

    var readyDocuments: [Document] { documents.filter(\.isReady) }

    var totalPages: Int { readyDocuments.reduce(0) { $0 + $1.pageCount } }

    var totalBytes: Int { readyDocuments.reduce(0) { $0 + $1.bytes } }

    var totalSheets: Int { readyDocuments.reduce(0) { $0 + sheetCount(of: $1) } }

    /// 보낼 준비가 끝난 것만. 미리보기를 아직 만드는 중이면 아직 보낼 수 없다 — 그때
    /// 보내면 화면이 보여 준 것과 다른 것이 나간다.
    var isPreparingPreviews: Bool {
        documents.contains { $0.isReady && $0.previewSignature != options(for: $0).previewSignature }
    }

    func validationMessage(for document: Document) -> String? {
        let value = document.printOptions
        if !PrintOptions.isValidRange(value.pageRange) { return "쪽 범위를 확인하세요." }
        if !capabilities.pageSizes.contains(value.paper) { return "이 프린터가 지원하는 용지를 고르세요." }
        if value.grayscale && !capabilities.supportsMonochrome { return "이 프린터의 흑백 지원을 확인할 수 없습니다." }
        if value.sides != .oneSided && value.sides != .manualDuplex && !capabilities.supportsDuplex {
            return "자동 양면을 지원하지 않습니다. 단면 또는 수동 양면을 고르세요."
        }
        return nil
    }

    var canPrint: Bool {
        !isSending && !isPreparingPreviews && !readyDocuments.isEmpty && status == .ready
            && !documents.contains { $0.manualFrontJob != nil }
            && readyDocuments.allSatisfy { validationMessage(for: $0) == nil && $0.composed != nil }
    }

    func canPrintDocument(_ document: Document) -> Bool {
        !isSending && status == .ready && document.isReady && document.composed != nil
            && document.previewSignature == document.printOptions.previewSignature
            && validationMessage(for: document) == nil
            && !documents.contains { $0.manualFrontJob != nil }
    }

    func printAll(only id: UUID? = nil) {
        beginPrint(only: id, confirmation: nil)
    }

    private func beginPrint(only id: UUID?, confirmation: LargePrintConfirmation?) {
        let ready: [Document]
        if let id {
            guard let document = documents.first(where: { $0.id == id }), canPrintDocument(document) else { return }
            ready = [document]
        } else {
            guard canPrint else { return }
            ready = readyDocuments
        }
        let manualIndex = ready.firstIndex { $0.printOptions.sides == .manualDuplex }
        let documents = manualIndex.map { Array(ready.prefix($0 == 0 ? 1 : $0)) } ?? ready
        let matchesConfirmation = confirmation.map {
            $0.documentIDs == documents.map(\.id) && $0.options == documents.map(\.printOptions)
                && $0.printer == selectedPrinter
        } ?? false
        if let message = Self.largePrintMessage(for: documents), !matchesConfirmation {
            largePrintConfirmation = LargePrintConfirmation(onlyID: id, documentIDs: documents.map(\.id),
                options: documents.map(\.printOptions), printer: selectedPrinter, message: message)
            return
        }
        let printerName = selectedPrinter
        let grayscale = grayscaleAvailable
        let link = link
        // 보내기 전의 큐. 중간에 끊겼을 때 **우리가 만든** 잘린 작업만 골라내는 기준이 된다.
        isSending = true
        scheduledDocuments = Set(documents.map(\.id))
        cancellationRequests.subtract(scheduledDocuments)
        sendTask = Task { [weak self] in
            guard let model = self else { return }
            defer { model.scheduledDocuments = [] }
            for document in documents {
                guard !Task.isCancelled else { break }
                let id = document.id
                guard !model.cancellationRequests.contains(id) else { continue }
                let token = UUID()
                if let index = model.documents.firstIndex(where: { $0.id == id }) {
                    model.documents[index].submissionTokens.insert(token)
                }
                model.mark(id, .sending(0))
                do {
                    // 미리보기가 그린 바로 그 파일을 보낸다. 다른 파일을 보내는 순간
                    // 미리보기는 거짓말이 된다.
                    guard let composed = document.composed else {
                        throw AgentError.processFailed("미리보기를 아직 만들지 못했습니다.")
                    }
                    var documentOptions = document.printOptions
                    let manual = documentOptions.sides == .manualDuplex
                    let copies = documentOptions.copies
                    let pass = manual ? try await Task.detached(priority: .userInitiated) {
                        try ManualDuplex.compose(composed.url, copies: copies, backs: false, reverse: false, rotate: false)
                    }.value : nil
                    defer { if let pass { try? FileManager.default.removeItem(at: pass) } }
                    try Task.checkCancellation()
                    if model.cancellationRequests.contains(id) { throw CancellationError() }
                    if manual { documentOptions.copies = 1; documentOptions.sides = .oneSided }
                    let command = PrintCommand.send(
                        options: documentOptions, printer: printerName,
                        title: PrintCommand.title(for: document.source.lastPathComponent, token: token),
                        grayscaleAvailable: grayscale, composedLocally: manual || composed.appliedLocally
                    )
                    let reply = try await model.transmit(id, link: link, command: command, file: pass ?? composed.url) { [weak model] fraction in
                        Task { @MainActor in
                            guard let model, let current = model.documents.first(where: { $0.id == id }),
                                  case .sending = current.state else { return }
                            model.mark(id, .sending(fraction))
                        }
                    }
                    let job = CUPSOutput.jobID(reply.output) ?? "접수됨"
                    if let index = model.documents.firstIndex(where: { $0.id == id }) {
                        model.documents[index].submittedJobs.append(job)
                    }
                    if model.cancellationRequests.contains(id) || Task.isCancelled {
                        model.mark(id, .sent(job), host: reply.host)
                        await Task { await model.cancelJob(job) }.value
                        continue
                    }
                    if manual {
                        if let index = model.documents.firstIndex(where: { $0.id == id }) {
                            model.documents[index].manualFrontJob = job
                            model.documents[index].manualPrinter = printerName
                        }
                        model.mark(id, .awaitingBacks(job), host: reply.host)
                    } else {
                        model.mark(id, .sent(job), host: reply.host)
                    }
                } catch is CancellationError {
                    model.mark(id, .canceled(nil))
                    await Task { await model.cancelOrphanJobs(tokens: [token], printer: printerName) }.value
                } catch {
                    if model.cancellationRequests.contains(id) || Task.isCancelled {
                        model.mark(id, .canceled(nil))
                        await Task { await model.cancelOrphanJobs(tokens: [token], printer: printerName) }.value
                    } else {
                        model.mark(id, .failed(error.localizedDescription))
                    }
                }
            }
            await model.finishSending()
        }
    }

    /// An interrupted upload may leave a partial CUPS job. Match our random
    /// submission token, never infer ownership from jobs appearing in a queue diff.
    private func cancelOrphanJobs(tokens: Set<UUID>, printer: String) async {
        let link = link
        do {
            let reply = try await link.run(PrintCommand.inspect(printer: printer), timeout: 25)
            let output = Self.split(reply.output)["JOBS"] ?? ""
            guard PrintJobStatus.isValidResponse(output) else { throw PrintError.commandFailed("작업 조회 실패") }
            let jobs = PrintJobStatus.parse(output, printer: printer).filter {
                !$0.state.isTerminal && PrintCommand.owns($0, tokens: tokens)
            }
            for job in jobs {
                _ = try await link.run(PrintCommand.cancel(job.id), timeout: 20, mutating: true)
                if let index = documents.firstIndex(where: { PrintCommand.owns(job, tokens: $0.submissionTokens) }) {
                    documents[index].submittedJobs.append(job.id)
                    documents[index].state = .canceled(job.id)
                }
            }
        } catch {
            for index in documents.indices where !documents[index].submissionTokens.isDisjoint(with: tokens) {
                documents[index].state = .failed("전송 중단 · 서버 취소 여부 확인 필요 · 출력 현황을 확인하세요")
            }
            errorMessage = "전송을 중단했지만 서버에 일부 접수됐는지 확인하지 못했습니다. 출력 현황에서 확인해 주세요. " + error.localizedDescription
        }
    }

    private func transmit(_ id: UUID, link: PrintTransport, command: String, file: URL,
                          progress: @escaping @Sendable (Double) -> Void) async throws -> PrinterLink.Reply {
        let task = Task { try await link.run(command, sending: file, timeout: 300, progress: progress) }
        transferDocument = id
        transferTask = task
        defer { transferDocument = nil; transferTask = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
    }

    func cancelDocument(_ id: UUID) {
        guard let document = documents.first(where: { $0.id == id }), !isFinished(document) else { return }
        if let job = document.jobID {
            cancel(PrintQueueEntry(id: job, owner: "", bytes: 0, submitted: ""))
        } else {
            cancellationRequests.insert(id)
            if transferDocument == id { transferTask?.cancel() }
            if case .sending = document.state {
                // The send loop will reconcile a possible receipt before marking canceled.
            } else {
                mark(id, .canceled(nil))
            }
        }
    }

    func canPrintBacks(_ document: Document) -> Bool {
        guard case .awaitingBacks(let job) = document.state else { return false }
        if jobsAvailable, let report = printJobs.first(where: { $0.id == job }), report.state != .completed { return false }
        return !isSending && status == .ready && !queue.contains { $0.id == job }
            && document.manualPrinter == selectedPrinter && printer?.isBlocked == false
    }

    func printBacks(_ id: UUID, reverse: Bool, rotate: Bool) {
        guard let document = documents.first(where: { $0.id == id }), canPrintBacks(document),
              let composed = document.composed else { return }
        let link = link
        let printerName = selectedPrinter
        let grayscale = grayscaleAvailable
        isSending = true
        scheduledDocuments = [id]
        cancellationRequests.remove(id)
        let token = UUID()
        if let index = documents.firstIndex(where: { $0.id == id }) { documents[index].submissionTokens.insert(token) }
        mark(id, .sending(0))
        sendTask = Task { [weak self] in
            guard let model = self else { return }
            defer { model.scheduledDocuments = [] }
            do {
                let pass = try await Task.detached(priority: .userInitiated) {
                    try ManualDuplex.compose(composed.url, copies: document.printOptions.copies,
                                             backs: true, reverse: reverse, rotate: rotate)
                }.value
                defer { try? FileManager.default.removeItem(at: pass) }
                try Task.checkCancellation()
                if model.cancellationRequests.contains(id) { throw CancellationError() }
                var options = document.printOptions
                options.copies = 1
                options.sides = .oneSided
                let command = PrintCommand.send(options: options, printer: printerName,
                    title: PrintCommand.title(for: document.source.lastPathComponent + " (뒷면)", token: token),
                    grayscaleAvailable: grayscale, composedLocally: true)
                let reply = try await model.transmit(id, link: link, command: command, file: pass) { [weak model] fraction in
                    Task { @MainActor in
                        guard let model, let current = model.documents.first(where: { $0.id == id }),
                              case .sending = current.state else { return }
                        model.mark(id, .sending(fraction))
                    }
                }
                if let index = model.documents.firstIndex(where: { $0.id == id }) {
                    model.documents[index].manualFrontJob = nil
                    if let job = CUPSOutput.jobID(reply.output) { model.documents[index].submittedJobs.append(job) }
                }
                let job = CUPSOutput.jobID(reply.output) ?? "접수됨"
                model.mark(id, .sent(job), host: reply.host)
                if model.cancellationRequests.contains(id) || Task.isCancelled {
                    await Task { await model.cancelJob(job) }.value
                }
            } catch {
                if model.cancellationRequests.contains(id) || Task.isCancelled {
                    if let index = model.documents.firstIndex(where: { $0.id == id }) {
                        model.documents[index].manualFrontJob = nil
                        model.documents[index].manualPrinter = nil
                    }
                    model.mark(id, .canceled(nil))
                    await Task { await model.cancelOrphanJobs(tokens: [token], printer: printerName) }.value
                } else {
                    // A failed submission may have reached CUPS. Do not silently retry backs.
                    model.mark(id, .awaitingBacks(document.manualFrontJob ?? "접수됨"))
                    model.errorMessage = "뒷면 전송을 확인하지 못했습니다. 프린터와 서버 큐를 확인한 뒤 다시 시도하세요. 중복 인쇄에 주의하세요. " + error.localizedDescription
                }
            }
            model.isSending = false
            await model.refresh()
            model.watchAfterSending()
        }
    }

    func stop() {
        for id in scheduledDocuments { cancelDocument(id) }
        sendTask?.cancel()
        transferTask?.cancel()
    }

    private func mark(_ id: UUID, _ state: Document.State, host: String = "") {
        guard let index = documents.firstIndex(where: { $0.id == id }) else { return }
        documents[index].state = state
        if !host.isEmpty { lastHost = host }
    }

    private func finishSending() async {
        isSending = false
        await refresh()
        watchAfterSending()
    }

    /// 보낸 뒤 잠깐만 지켜본다.
    ///
    /// 종이가 없다는 것을 CUPS는 **작업이 시작되기 전까지 모른다.** 큐에 넣은 직후의
    /// 상태는 여전히 `대기 중 · 이상 없음`이고, 프린터가 종이를 물려고 해 봐야 비로소
    /// `media-empty`가 나타난다. 그래서 보낸 뒤 30초 동안 몇 번 더 물어본다. 배경에서
    /// 상시로 도는 폴링이 아니라, 방금 시작한 일이 어떻게 되는지 보는 것이다.
    private func watchAfterSending() {
        guard documents.contains(where: { $0.isSent || $0.manualFrontJob != nil }) else { return }
        watchTask?.cancel()
        isWatching = true
        watchTask = Task { [weak self] in
            guard let model = self else { return }
            for _ in 0..<6 {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { break }
                await model.refresh()
                // 문제가 드러났거나 큐가 비었으면 더 볼 것이 없다.
                if model.printer?.isBlocked == true { break }
                if model.queue.isEmpty { break }
            }
            model.stopWatching()
        }
    }

    private func stopWatching() { isWatching = false }

    /// 종이를 채운 뒤 큐를 다시 켠다. CUPS는 종이가 없어 실패한 큐를 스스로 끄고,
    /// 채워 넣었다고 저절로 켜지 않는다 — 그 한 번을 여기서 누른다.
    func enablePrinter() {
        let name = selectedPrinter
        guard !name.isEmpty else { return }
        let link = link
        Task { [weak self] in
            do {
                _ = try await link.run(PrintCommand.enable(printer: name), timeout: 20, mutating: true)
            } catch {
                self?.errorMessage = error.localizedDescription
            }
            await self?.refresh()
        }
    }

    func cancel(_ entry: PrintQueueEntry) {
        Task { await cancelJob(entry.id) }
    }

    private func cancelJob(_ id: String) async {
        guard !cancelingJobs.contains(id) else { return }
        cancelingJobs.insert(id)
        defer { cancelingJobs.remove(id) }
        do {
            _ = try await link.run(PrintCommand.cancel(id), timeout: 20, mutating: true)
        } catch {
            errorMessage = "취소를 확인하지 못했습니다 · \(id) · " + error.localizedDescription
        }
        await refresh()
    }

    /// 종이 한 장으로 길이 열려 있는지 확인한다. 버튼 한 번이 곧 실행이다.
    func printTestPage() {
        guard !isSending else { return }
        let options = options
        let printerName = selectedPrinter
        let grayscale = grayscaleAvailable
        let link = link
        isSending = true
        sendTask = Task { [weak self] in
            do {
                let page = try PrintPreparation.testPage(paper: options.paper)
                var single = PrintOptions()
                single.paper = options.paper
                let command = PrintCommand.send(
                    options: single, printer: printerName, title: "테스트 페이지",
                    grayscaleAvailable: grayscale, composedLocally: false
                )
                let reply = try await link.run(command, sending: page, timeout: 120)
                try? FileManager.default.removeItem(at: page)
                await MainActor.run {
                    self?.lastHost = reply.host
                    self?.errorMessage = "테스트 페이지를 큐에 넣었습니다 · \(CUPSOutput.jobID(reply.output) ?? "접수됨")"
                }
            } catch {
                await MainActor.run { self?.errorMessage = error.localizedDescription }
            }
            await self?.finishSending()
        }
    }

    // MARK: 개요 타일

    var overviewValue: String {
        switch status {
        case .idle: return "확인 전"
        case .checking: return "확인 중…"
        case .ready:
            if printer?.isBlocked == true { return "손봐야 합니다" }
            return printer?.state.title ?? "대기 중"
        case .failed: return "닿지 않음"
        }
    }

    var overviewDetail: String {
        switch status {
        case .idle: return "열면 서버에 한 번 물어봅니다"
        case .checking: return routeText.isEmpty ? "집 서버를 부르는 중" : routeText
        case .ready:
            if let trouble = printer?.troubles.first(where: { $0.severity != .report }) { return trouble.text }
            let name = printer?.displayName ?? "프린터"
            let waiting = queue.isEmpty ? "" : " · 큐 \(queue.count)건"
            return "\(name)\(waiting)"
        case .failed(let message): return message
        }
    }
}

// MARK: - 다른 화면에서 넘기기

/// 결과 하나를 프린터로 넘기는 길.
///
/// 환경 값인 이유: 결과 카드(`ToolResultCard`)는 자기 도구의 모델만 알고 컨트롤러를 모른다.
/// 프린트 하나 때문에 다섯 도구의 뷰에 컨트롤러를 끌어들이면, 그 다섯 자리가 모두 프린트를
/// 아는 코드가 된다. 환경으로 내려 주면 아는 곳은 창의 뿌리 한 군데뿐이다.
private struct SendToPrinterKey: EnvironmentKey {
    static let defaultValue: @MainActor @Sendable ([URL]) -> Void = { _ in }
}

extension EnvironmentValues {
    var sendToPrinter: @MainActor @Sendable ([URL]) -> Void {
        get { self[SendToPrinterKey.self] }
        set { self[SendToPrinterKey.self] = newValue }
    }
}

// MARK: - 화면

struct PrintView: View {
    @ObservedObject var controller: AutomationController
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        PrintWorkspace(model: controller.printing, openSettings: { openSettings() }) { directory in
            controller.chooseFilesToPrint(startingAt: directory)
        }
    }
}
private struct PrintWorkspace: View {
    @ObservedObject var model: PrintModel
    let openSettings: () -> Void
    let choose: (URL?) -> Void

    var body: some View {
        WorkspaceScreen(title: AppSection.print.title, subtitle: AppSection.print.subtitle) {
            PrinterStatusPanel(model: model, openSettings: openSettings)
            PrintDocumentList(model: model)
            PrintActivityPanel(model: model, history: false)
            if !model.printers.isEmpty { PrintOptionsPanel(model: model) }
            PrintActivityPanel(model: model, history: true)
        }
        .onDrop(of: [UTType.fileURL], isTargeted: nil) { providers in
            guard !model.isSending else { return false }
            Task { @MainActor in
                let urls = await collectDroppedURLs(providers)
                guard !model.isSending else { return }
                model.add(urls)
            }
            return true
        }
        .filePasteTarget(isEnabled: !model.isSending, onURLs: { model.add($0) })
        .task { await model.observePrintActivity() }
        .sheet(item: $model.previewing) { target in
            PrintPreviewSheet(model: model, documentID: target.id)
        }
        .sheet(item: $model.manualGuidance) { target in
            ManualDuplexGuideSheet(model: model, documentID: target.documentID)
        }
        .alert("프린트", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("확인") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .confirmationDialog("30쪽 이상 인쇄 확인", isPresented: Binding(
            get: { model.largePrintConfirmation != nil },
            set: { if !$0 { model.largePrintConfirmation = nil } }
        ), titleVisibility: .visible) {
            Button("이 설정으로 인쇄") { model.confirmLargePrint() }
            Button("취소", role: .cancel) { model.largePrintConfirmation = nil }
        } message: {
            Text(model.largePrintConfirmation?.message ?? "")
        }
        .toolbar {
            ToolbarItem {
                Button("새로고침", systemImage: "arrow.clockwise") { Task { await model.refresh() } }
                    .disabled(model.status == .checking)
                    .help("프린터 상태와 큐를 서버에 다시 물어봅니다")
            }
            ToolbarItem {
                Menu("목록", systemImage: "ellipsis") {
                    Button("보낸 것 지우기", systemImage: "checkmark.circle") { model.clearFinished() }
                        .disabled(!model.hasFinished)
                    Button("목록 비우기", systemImage: "trash", role: .destructive) { model.clear() }
                        .disabled(model.documents.isEmpty || model.isSending)
                }
                .help("보낼 목록을 정리합니다")
            }
            ToolbarItem { PhotosPrintButton(model: model) }
            ToolbarSpacer(.flexible)
            ToolbarItem {
                FileSelectionMenu(choose: choose)
                    .disabled(model.isSending)
                    .help("인쇄할 파일이나 폴더를 고릅니다")
            }
            ToolbarItem {
                if model.isSending {
                    Button("이번 출력 취소", systemImage: "stop.fill") { model.stop() }
                        .tint(.red)
                        .toolbarKeepsTitle()
                        .help("이번에 보낸 작업과 남은 파일 전송을 취소합니다. 이미 나온 종이는 회수할 수 없습니다")
                } else {
                    Button(model.readyDocuments.first?.printOptions.sides == .manualDuplex ? "앞면 인쇄 · 파일 1개" : "인쇄 · \(model.readyDocuments.count)개", systemImage: "printer.fill") { model.printAll() }
                        .buttonStyle(.glassProminent)
                        .tint(.snuBlue)
                        .disabled(!model.canPrint)
                        .toolbarKeepsTitle()
                        .help("목록의 문서를 집 서버의 프린터로 보냅니다")
                }
            }
        }
        .animation(.appContent, value: model.documents.map(\.id))
        .animation(.appControl, value: model.status)
    }
}

/// 사진 앱에서 바로 인쇄. 다른 도구들과 같은 시스템 피커라 사진 권한을 요구하지 않는다.
private struct PhotosPrintButton: View {
    @ObservedObject var model: PrintModel
    @State private var selection: [PhotosPickerItem] = []

    var body: some View {
        PhotosPicker(selection: $selection, matching: .images) {
            Label("사진 앱에서…", systemImage: "photo.on.rectangle")
        }
        .buttonStyle(.glass)
        .disabled(model.isSending)
        .help("사진 앱에서 골라 바로 인쇄합니다")
        .toolbarKeepsTitle()
        .onChange(of: selection) { _, items in
            guard !items.isEmpty else { return }
            selection = []
            Task { @MainActor in
                var urls: [URL] = []
                for item in items {
                    if let picked = try? await item.loadTransferable(type: PickedFile.self) {
                        urls.append(picked.url)
                    }
                }
                guard !urls.isEmpty else {
                    model.errorMessage = "사진 앱에서 파일을 가져오지 못했습니다."
                    return
                }
                model.add(urls)
            }
        }
    }
}

/// 프린터가 지금 어떤 상태이고, 어느 길로 닿았는가.
private struct PrinterStatusPanel: View {
    @ObservedObject var model: PrintModel
    let openSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.m) {
                Image(systemName: symbol)
                    .font(.title2)
                    .foregroundStyle(tint)
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text(headline).font(.headline)
                    if !detail.isEmpty {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer()
                if model.status == .checking || model.isWatching { ProgressView().controlSize(.small) }
                if model.printer?.state == .stopped {
                    // 종이를 채운 뒤 눌러야 하는 버튼. CUPS는 스스로 켜지 않는다.
                    Button("다시 켜기") { model.enablePrinter() }
                        .buttonStyle(.glassProminent)
                        .tint(.snuBlue)
                        .help("멈춘 큐를 다시 켭니다. 종이를 채운 뒤 누르세요")
                }
                if !model.isConfigured {
                    Button("설정 열기") { openSettings() }
                        .buttonStyle(.glass)
                }
            }

            // 종이가 없다·토너가 없다는 여기 있어야 한다. 프린터 앞까지 걸어가서 알게 되는
            // 것은 집 안에서도 늦고, 집 밖에서는 알 방법 자체가 없다.
            ForEach(model.printer?.troubles ?? []) { trouble in
                Label(trouble.text, systemImage: trouble.severity.symbol)
                    .font(.callout)
                    .foregroundStyle(trouble.severity == .report ? Color.secondary : .orange)
                    .help(trouble.keyword)
            }

            if let printer = model.printer {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    if printer.markerLevels.isEmpty {
                        Label("토너 상태 확인 불가 · 서버가 소모품 정보를 제공하지 않습니다", systemImage: "questionmark.circle")
                        Text("본체에 표시된 토너 교체 경고가 앱에 전달되지 않을 수 있습니다.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(printer.markerLevels.enumerated()), id: \.offset) { index, level in
                            let name = printer.markerNames.indices.contains(index) ? printer.markerNames[index] : "소모품 \(index + 1)"
                            Text("\(name): \(level >= 0 ? "\(level)%" : "잔량 확인 불가")")
                        }
                    }
                    if printer.troubles.isEmpty {
                        Text("서버가 보고한 경고 없음 · 본체의 정상 상태를 보장하지 않습니다")
                            .foregroundStyle(.secondary)
                    }
                    if let checked = model.lastCheckedAt {
                        Text("마지막 조회: \(checked.formatted(date: .omitted, time: .standard)) · 이 탭에서 30초마다 갱신")
                            .foregroundStyle(.secondary)
                    }
                }.font(.caption).textSelection(.enabled)
            }

            if model.printers.count > 1 {
                Picker("프린터", selection: $model.selectedPrinter) {
                    ForEach(model.printers) { printer in
                        Text(printer.displayName).tag(printer.name)
                    }
                }
                .frame(maxWidth: 320)
            }

            HStack(spacing: Spacing.l) {
                if !model.routeText.isEmpty {
                    Label(model.routeText, systemImage: model.isOutsideHome ? "antenna.radiowaves.left.and.right" : "house")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !model.capabilities.readyPaperNames.isEmpty {
                    Label("물릴 수 있는 용지: \(model.capabilities.readyPaperNames.joined(separator: ", "))", systemImage: "tray")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help("프린터가 물릴 수 있다고 말하는 규격입니다. 트레이에 종이가 실제로 들어 있는지는 알려 주지 않습니다")
                }
                Spacer()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Spacing.l)
        .glassPanel()
    }

    private var symbol: String {
        switch model.status {
        case .ready: model.printer?.isBlocked == true ? "exclamationmark.triangle.fill" : (model.printer?.state.symbol ?? "printer")
        case .failed: "exclamationmark.triangle.fill"
        default: "printer"
        }
    }

    private var tint: Color {
        switch model.status {
        case .failed: .orange
        case .ready: model.printer?.isBlocked == true ? .orange : .snuBlueLabel
        default: .secondary
        }
    }

    private var headline: String {
        switch model.status {
        case .idle: return "아직 확인하지 않았습니다"
        case .checking: return model.printer.map { "\($0.displayName) · 상태 갱신 중" } ?? "프린터 확인 중…"
        case .ready:
            guard let printer = model.printer else { return "프린터가 없습니다" }
            return "\(printer.displayName) · 서버 \(printer.state.title)"
        case .failed: return "프린터에 닿지 못했습니다"
        }
    }

    private var detail: String {
        switch model.status {
        case .idle: return "새로고침을 누르면 프린터 상태와 큐를 읽어 옵니다."
        case .checking: return "적어 둔 주소를 순서대로 시도합니다 — 집 주소가 먼저, 안 되면 밖에서 쓰는 주소."
        case .ready:
            var lines: [String] = []
            if model.isWatching { lines.append("보낸 작업이 큐에서 빠지는지 지켜보는 중입니다.") }
            if let reason = model.printer?.reason, !reason.isEmpty, model.printer?.troubles.isEmpty == true {
                lines.append(reason)
            }
            if model.isOutsideHome {
                lines.append("집 밖에서 붙어 있습니다. 보내는 만큼 모바일 데이터를 씁니다.")
            }
            return lines.joined(separator: " ")
        case .failed(let message): return message
        }
    }
}

private struct PrintOptionsPanel: View {
    @ObservedObject var model: PrintModel
    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            DisclosureGroup("새 파일의 기본 인쇄 설정") {
                PrintOptionFields(options: $model.options, capabilities: model.capabilities)
                    .padding(.top, Spacing.s)
                HStack {
                    Text("새로 추가하는 파일에 적용됩니다. 기존 파일은 각 항목에서 바꿀 수 있습니다.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("대기 파일에 모두 적용") { model.applyDefaultsToAll() }
                        .help("파일별 쪽 범위는 유지하고 나머지 설정을 덮어씁니다")
                }
            }
            DisclosureGroup("수동 양면 도움말 · 방향 시험") {
                Button("방향 시험 파일 추가 · 종이 2장") { model.addManualDuplexTest() }
                    .disabled(model.documents.contains { $0.manualFrontJob != nil })
                Text("수동 양면은 앞면 출력 후 종이를 다시 넣어 진행합니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(Spacing.l).glassPanel().disabled(model.isSending)
    }
}

private struct PrintOptionFields: View {
    @Binding var options: PrintOptions
    let capabilities: PrinterCapabilities
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), alignment: .leading)], alignment: .leading, spacing: Spacing.m) {
            Stepper("부수 \(options.copies)부", value: $options.copies, in: 1...99)
            Picker("용지", selection: $options.paper) {
                ForEach(Array(Set(capabilities.pageSizes + [options.paper])).sorted(), id: \.self) { size in
                    Text(PaperGeometry.title(for: size)).tag(size)
                }
            }
            Picker("한 면에", selection: $options.numberUp) {
                ForEach([1, 2, 4, 6, 9, 16], id: \.self) { Text("\($0)쪽").tag($0) }
            }
            Picker("회전", selection: $options.rotation) {
                ForEach(PrintOptions.Rotation.allCases) { Text($0.title).tag($0) }
            }
            Picker("인쇄 면", selection: $options.sides) {
                Text("단면").tag(PrintOptions.Sides.oneSided)
                Text("수동 양면").tag(PrintOptions.Sides.manualDuplex)
                if capabilities.supportsDuplex {
                    Text("자동 양면 · 긴 쪽").tag(PrintOptions.Sides.twoSidedLongEdge)
                    Text("자동 양면 · 짧은 쪽").tag(PrintOptions.Sides.twoSidedShortEdge)
                }
            }
            Toggle("흑백", isOn: $options.grayscale)
                .disabled(!capabilities.supportsMonochrome)
                .help(capabilities.supportsMonochrome ? "미리보기도 흑백으로 표시합니다" : "프린터가 흑백 지원 정보를 제공하지 않았습니다")
            Toggle("용지에 맞추기", isOn: $options.fitToPage)
            Toggle("논문 뒷부분·참고문헌 제외", isOn: $options.excludeReferences)
                .help("논문을 감지하면 참고문헌·부록·뒤쪽 그림·감사·저자 정보만 있는 페이지를 통째로 제외합니다. 본문 혼합 페이지는 전체 유지합니다. 다른 문서는 기존 참고문헌 제외를 적용하며, 텍스트 없는 스캔본은 유지합니다")
        }
    }
}

private struct PrintDocumentList: View {
    @ObservedObject var model: PrintModel

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack {
                Label("지금 출력할 문서", systemImage: "doc.on.doc").font(.headline)
                Spacer()
                Text("준비 \(model.readyDocuments.count)개 · 예상 \(model.totalSheets)장")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            if model.currentDocuments.isEmpty {
                Text("상단의 파일 선택 버튼을 누르거나 창에 파일을 드롭하세요. 복사한 파일은 ⌘V로 붙여넣을 수 있습니다.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ForEach(model.currentDocuments) { document in
                PrintDocumentRow(model: model, document: document)
            }
        }
    }
}

private struct PrintDocumentRow: View {
    @ObservedObject var model: PrintModel
    let document: PrintModel.Document
    @State private var expanded = false
    private var options: Binding<PrintOptions> {
        Binding(get: { model.documents.first { $0.id == document.id }?.printOptions ?? document.printOptions },
                set: { model.setOptions($0, for: document.id) })
    }
    private var locked: Bool { model.isSending || model.isFinished(document) || document.isSent || document.manualFrontJob != nil }
    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack(spacing: Spacing.m) {
                Button { model.previewing = .init(id: document.id) } label: {
                    Group {
                        if let thumbnail = document.thumbnail {
                            Image(decorative: thumbnail, scale: 1).resizable().scaledToFit()
                        } else { Image(systemName: "doc.text").font(.title2).foregroundStyle(.secondary) }
                    }.frame(width: 46, height: 60)
                }.buttonStyle(.plain).disabled(document.composed == nil).help("인쇄 미리보기")
                VStack(alignment: .leading, spacing: 4) {
                    Text(document.source.lastPathComponent).font(.headline).lineLimit(2).textSelection(.enabled)
                    Text(model.statusText(for: document)).font(.caption).foregroundStyle(statusColor)
                    if let report = model.printJob(for: document) {
                        Text(model.progressText(for: document, report: report)).font(.caption).foregroundStyle(.secondary)
                        if let progress = report.progress, !report.state.isTerminal { ProgressView(value: progress).frame(maxWidth: 240) }
                    }
                    Text(summary).font(.caption).foregroundStyle(.secondary)
                    if let count = document.composed?.contentPages {
                        Text("원본 \(document.pageCount)쪽 → 출력 \(count)쪽").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                if case .sending(let fraction) = document.state {
                    VStack {
                        Text("파일 전송 \(Int(min(1, max(0, fraction)) * 100))%")
                            .font(.caption).monospacedDigit()
                        ProgressView(value: min(1, max(0, fraction))).frame(width: 100)
                    }
                } else {
                    Button("미리보기") { model.previewing = .init(id: document.id) }
                        .disabled(document.composed == nil)
                }
                Button("목록에서 빼기", systemImage: "xmark.circle") { model.remove(document) }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).disabled(model.isSending)
            }
            if document.jobID == nil, !model.isFinished(document) {
                Button(model.cancellationRequests.contains(document.id) ? "취소 처리 중…" : "이 파일 인쇄 취소", systemImage: "xmark.circle") {
                    model.cancelDocument(document.id)
                }.font(.caption).disabled(model.cancellationRequests.contains(document.id))
            }
            if !document.isSent && !document.isPrinted && document.manualFrontJob == nil {
                Toggle("논문 뒷부분·참고문헌 제외", isOn: options.excludeReferences)
                    .toggleStyle(.checkbox).disabled(locked)
                if let summary = document.composed?.referencesSummary, !summary.isEmpty {
                    Text(summary).font(.caption).foregroundStyle(summary.contains("확인 필요") || summary.contains("불가") ? Color.orange : .secondary)
                } else if document.isReady {
                    Label("인쇄 미리보기 준비 중…", systemImage: "hourglass").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let job = document.jobID, document.manualFrontJob == nil {
                HStack {
                    Button("출력물 확인 완료", systemImage: "checkmark.circle") { model.confirmOutput(job) }
                        .help("종이가 모두 나온 것을 직접 확인했을 때 누르세요. 서버 작업은 변경하지 않습니다")
                    Spacer()
                    if document.isSent, model.queue.contains(where: { $0.id == job }) {
                        Button("작업 취소", role: .destructive) {
                            model.cancel(PrintQueueEntry(id: job, owner: "", bytes: 0, submitted: ""))
                        }.disabled(model.cancelingJobs.contains(job) || model.status != .ready)
                    }
                }.font(.caption)
            }
            if document.printOptions.sides == .manualDuplex {
                Button("종이 넣는 방법 · 안내 다시 보기", systemImage: "questionmark.circle") {
                    model.showManualGuide(for: document.id)
                }
            }
            if document.manualFrontJob != nil {
                ManualDuplexGuide(model: model, document: document)
            } else if !document.isSent && !document.isPrinted {
                HStack {
                    Text("쪽 범위").font(.caption)
                    TextField("전체 (예: 1-4, 8)", text: options.pageRange)
                        .frame(maxWidth: 200).textFieldStyle(.roundedBorder)
                        .accessibilityLabel("\(document.source.lastPathComponent) 쪽 범위")
                    Text("/ \(document.pageCount)쪽").font(.caption).foregroundStyle(.secondary)
                }.disabled(locked)
                if let message = model.validationMessage(for: document) {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
                DisclosureGroup("이 파일의 인쇄 설정", isExpanded: $expanded) {
                    PrintOptionFields(options: options, capabilities: model.capabilities).padding(.top, Spacing.s)
                }.disabled(locked)
                if document.printOptions.sides == .manualDuplex {
                    Text("앞면 → 종이 재급지 안내 → 뒷면 순서입니다. 파일 하나씩 진행하며, 마지막 홀수 면의 뒷면은 비워 둡니다.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }.padding(Spacing.m).contentCard()
    }
    private var statusColor: Color {
        if case .failed = document.state { return .red }
        return .secondary
    }
    private var summary: String {
        let value = document.printOptions
        return "\(value.paper) · \(value.grayscale ? "흑백" : "컬러") · 한 면에 \(value.numberUp)쪽 · \(value.sides.title) · \(value.copies)부 · 종이 \(model.sheetCount(of: document))장"
    }
}

/// 나올 종이를 한 장씩 크게.
///
/// 그리는 대상은 **서버로 보낼 바로 그 파일**이다. 모아찍기와 쪽 범위는 이미 그 안에
/// 들어가 있으므로, 여기 보이는 것과 종이에 나오는 것이 어긋날 자리가 없다.
private struct PrintPreviewSheet: View {
    @ObservedObject var model: PrintModel
    let documentID: UUID

    @Environment(\.dismiss) private var dismiss
    @State private var index = 0
    @State private var image: CGImage?
    @State private var isRendering = false

    private var document: PrintModel.Document? {
        model.documents.first { $0.id == documentID }
    }

    private var sheets: Int { document?.composed?.sheets ?? 0 }

    var body: some View {
        VStack(spacing: Spacing.m) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(document?.source.lastPathComponent ?? "미리보기")
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(caption).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("닫기") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            if let document {
                Toggle("논문 뒷부분·참고문헌 제외", isOn: Binding(
                    get: { document.printOptions.excludeReferences },
                    set: { value in
                        var options = document.printOptions
                        options.excludeReferences = value
                        model.setOptions(options, for: document.id)
                    }
                )).toggleStyle(.checkbox)
                    .disabled(model.isSending || document.isSent || document.isPrinted || document.manualFrontJob != nil)
                if let summary = document.composed?.referencesSummary {
                    Text(summary).font(.caption).foregroundStyle(summary.contains("확인 필요") || summary.contains("불가") ? Color.orange : .secondary)
                } else {
                    Label("변경한 설정으로 미리보기 갱신 중…", systemImage: "hourglass").font(.caption)
                }
            }

            ZStack {
                RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                    .fill(.quaternary.opacity(0.4))
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .padding(Spacing.m)
                        .shadow(radius: 3, y: 1)
                } else if isRendering {
                    ProgressView()
                } else {
                    EmptyResults(symbol: "doc", message: "이 장을 그리지 못했습니다.")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            HStack(spacing: Spacing.l) {
                Button("이전 장", systemImage: "chevron.left") { index = max(0, index - 1) }
                    .disabled(index <= 0)
                    .keyboardShortcut(.leftArrow, modifiers: [])
                    .labelStyle(.iconOnly)
                Text("\(index + 1) / \(max(1, sheets))")
                    .font(.callout.monospacedDigit())
                    .frame(minWidth: 70)
                Button("다음 장", systemImage: "chevron.right") { index = min(sheets - 1, index + 1) }
                    .disabled(index >= sheets - 1)
                    .keyboardShortcut(.rightArrow, modifiers: [])
                    .labelStyle(.iconOnly)
                Spacer()
                Button(document?.printOptions.sides == .manualDuplex ? "이 파일 앞면 인쇄" : "이 파일 인쇄") {
                    dismiss()
                    model.printAll(only: documentID)
                }
                .buttonStyle(.glassProminent)
                .tint(.snuBlue)
                .disabled(document.map { !model.canPrintDocument($0) } ?? true)
            }
        }
        .padding(Spacing.l)
        .frame(minWidth: 620, minHeight: 700)
        .onChange(of: sheets) { _, count in index = min(index, max(0, count - 1)) }
        .task(id: renderKey) { await render() }
    }

    /// 장을 넘기거나 설정을 바꾸면 다시 그린다.
    private var renderKey: String {
        "\(documentID)|\(index)|\(document?.previewSignature ?? "")|\(document?.printOptions.grayscale ?? false)"
    }

    private var caption: String {
        guard let document else { return "" }
        let options = model.options(for: document)
        var parts = [options.paper]
        if options.rotation != .none { parts.append(options.rotation.title) }
        if options.numberUp > 1 { parts.append("모아찍기 \(options.numberUp)장") }
        if options.grayscale { parts.append("흑백") }
        let range = document.pageRange.trimmingCharacters(in: .whitespaces)
        parts.append(range.isEmpty ? "원본 \(document.pageCount)쪽" : "원본 \(range)쪽")
        if let count = document.composed?.contentPages { parts.append("출력 \(count)쪽") }
        if options.copies > 1 { parts.append("\(options.copies)부") }
        parts.append("종이 \(model.sheetCount(of: document))장")
        return parts.joined(separator: " · ")
    }

    private func render() async {
        guard sheets > 0 else { image = nil; return }
        isRendering = true
        let rendered = await model.previewImage(for: documentID, sheet: min(index, sheets - 1), maxPixel: 1400)
        guard !Task.isCancelled else { return }
        image = rendered
        isRendering = false
    }
}

// MARK: - 개요 타일

struct PrintOverviewTile: View {
    @ObservedObject var model: PrintModel
    let open: () -> Void

    var body: some View {
        StatusTile(
            title: AppSection.print.title,
            value: model.overviewValue,
            detail: model.overviewDetail,
            symbol: AppSection.print.symbol,
            isBusy: model.isSending || model.status == .checking,
            isAlarming: model.printer?.state == .stopped,
            open: open
        )
    }
}

// MARK: - 설정 › 프린터

struct PrintSettingsTab: View {
    @ObservedObject var model: PrintModel

    var body: some View {
        Form {
            Section("프린터") {
                if model.printers.isEmpty {
                    Text("아직 프린터를 읽지 못했습니다. 프린트 탭에서 새로고침을 눌러 주세요.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Picker("기본 프린터", selection: $model.selectedPrinter) {
                        ForEach(model.printers) { printer in
                            Text(printer.displayName).tag(printer.name)
                        }
                    }
                }
                Picker("기본 용지", selection: $model.options.paper) {
                    ForEach(model.capabilities.pageSizes, id: \.self) { size in
                        Text(PaperGeometry.title(for: size)).tag(size)
                    }
                }
                Button("테스트 페이지 인쇄") { model.printTestPage() }
                    .disabled(model.isSending || model.status != .ready)
                Text("종이 한 장이 나옵니다. 이 Mac에서 집 서버의 프린터까지 길이 열려 있는지 확인하는 용도입니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("서버") {
                TextField("집에서 쓸 주소", text: $model.serverDraft.host, prompt: Text("192.168.0.x"))
                TextField("집 밖에서 쓸 주소", text: $model.serverDraft.alternateHost, prompt: Text("비워 두어도 됩니다"))
                TextField("계정", text: $model.serverDraft.user, prompt: Text("서버에 로그인하는 이름"))
                Stepper("SSH 포트: \(model.serverDraft.sshPort)", value: $model.serverDraft.sshPort, in: 1...65535)
                LabeledContent("지금 붙은 주소", value: model.routeText.isEmpty ? "아직 붙지 않았습니다" : model.routeText)
                Text("프린터는 집에 둔 서버(라즈베리파이 같은 것이면 충분합니다)에 USB로 붙어 있고, 이 앱은 SSH로 명령만 보냅니다. 집 주소와 집 밖에서 쓸 주소를 모두 적어 두면 어디에 있든 같은 화면이 그대로 뜹니다. **비워 두면 프린트 화면은 아무것도 하지 않습니다.** 서버가 없어도 나머지 기능은 그대로 씁니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("이 앱의 열쇠") {
                Text("앱은 `~/.ssh`를 읽지 않습니다. 터미널에서 되는 접속이 여기서는 되지 않는 이유이고, 그래서 이 앱만 쓰는 열쇠를 따로 만들어 서버에 한 번 등록합니다. 아래를 복사해 터미널에서 한 번 실행하세요.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("등록 명령 복사") {
                    let command = model.authorizationCommand()
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(command, forType: .string)
                }
                .disabled(!model.serverDraft.sanitised().isConfigured)
                Text("이 열쇠는 서버의 `authorized_keys`에서 언제든 지울 수 있습니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task { if model.status == .idle { await model.refresh() } }
        .onChange(of: model.serverDraft) { model.saveServerDraft() }
    }
}
