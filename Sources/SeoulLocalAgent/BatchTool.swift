import Foundation
import AppKit

// MARK: - 작업 항목

/// One file on its way through a batch tool.
///
/// 용량 줄이기 grew its own `CompressionItem` first, with before/after byte
/// counts baked in. Four more tools arrived that all have the same shape —
/// files in, files out, one progress bar each — but measure completely
/// different things, so the headline is a plain string the worker fills in
/// rather than a number this type knows how to interpret.
struct ToolJob: Identifiable, Sendable {
    enum State: Sendable, Equatable {
        case waiting
        case working(Double)
        case done
        case skipped(String)
        case failed(String)
    }

    let id = UUID()
    let source: URL
    var output: URL?
    var state: State = .waiting
    /// What changed, in the tool's own terms: "1920×1080 → 3840×2160".
    var detail = ""
    /// The one measured number worth reading at a glance: "−12 dB", "4.1 MB".
    var headline = ""
    /// Something the user needs told that is not a failure.
    var note: String?

    var isFinished: Bool { if case .done = state { true } else { false } }

    /// Stopped by the user — while running, or before it ever started.
    var isCancelled: Bool { if case .skipped = state { true } else { false } }

    var isFailed: Bool {
        switch state {
        case .failed, .skipped: true
        default: false
        }
    }

    var statusText: String {
        switch state {
        case .waiting: "대기 중"
        case .working(let fraction): fraction > 0 ? "처리 중 \(Int(fraction * 100))%" : "처리 중"
        case .done: note ?? headline
        case .skipped(let reason): reason
        case .failed(let message): message
        }
    }
}

/// Read from a file before any work starts, so the estimate knows how big the
/// job is and the card has something to show immediately.
struct ToolJobInfo: Sendable {
    var detail: String
    var estimatedSeconds: Double
}

struct ToolOutcome: Sendable {
    let output: URL
    var detail: String
    var headline: String
    var note: String?
}

// MARK: - 작업자

/// What a batch tool has to provide. Frozen at the moment the run starts, the
/// same way `CompressionRequest` is, so changing a picker mid-run cannot make
/// half the files come out differently from the other half.
protocol BatchToolWorker: Sendable {
    /// Lower-cased extensions this tool can handle. A dropped folder is filtered
    /// through this, and a file that does not match is never queued.
    var accepts: Set<String> { get }
    /// How many files may run at once. One for anything that goes through a
    /// single resident model or the one hardware encoder.
    var concurrency: Int { get }
    /// The suffix that lands in the saved file name: `강의-다듬음.m4a`.
    var saveSuffix: String { get }
    var historySettings: String { get }
    func outputExtension(for source: URL) -> String
    func inspect(_ source: URL) async throws -> ToolJobInfo
    func run(
        _ source: URL,
        to destination: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> ToolOutcome
}

extension BatchToolWorker {
    var historySettings: String { saveSuffix }
    var concurrency: Int { max(1, min(4, ProcessInfo.processInfo.activeProcessorCount / 2)) }
}

// MARK: - 남은 시간

/// The same idea as `CompressionProgressEstimator`, keyed by a plain string.
///
/// Deliberately a second, smaller copy rather than a generalisation of that
/// one: 용량 줄이기 is the most-used tab in the app and works, and rewriting its
/// estimator to add four callers would risk it for no gain the user can see.
struct ToolETA: Sendable {
    private struct Entry: Sendable {
        let bucket: String
        let estimate: Double
    }

    private var entries: [UUID: Entry] = [:]
    private var calibration: [String: Double] = [:]

    var isEmpty: Bool { entries.isEmpty }

    mutating func add(id: UUID, bucket: String, estimate: Double) {
        entries[id] = Entry(bucket: bucket, estimate: max(0.01, estimate))
    }

    mutating func finish(id: UUID, actual: Double) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        guard actual > 0.05, entry.estimate > 0 else { return }
        let ratio = min(10, max(0.1, actual / entry.estimate))
        calibration[entry.bucket] = (calibration[entry.bucket] ?? 1) * 0.6 + ratio * 0.4
    }

    mutating func drop(id: UUID) { entries.removeValue(forKey: id) }

    var remainingSeconds: Double {
        entries.values.reduce(0) { $0 + $1.estimate * (calibration[$1.bucket] ?? 1) }
    }

    static func text(_ seconds: Double) -> String {
        guard seconds > 0.5 else { return "" }
        if seconds < 60 { return "예상 남은 시간 약 \(max(1, Int(seconds.rounded())))초" }
        return "예상 남은 시간 약 \(max(1, Int((seconds / 60).rounded())))분"
    }
}

// MARK: - 작업 폴더

enum ToolWorkspace {
    static func rejectionMessage(_ urls: [URL], accepting extensions: Set<String>) -> String? {
        let rejected = urls.filter { url in
            var directory: ObjCBool = false
            if !FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) { return true }
            return !directory.boolValue && !extensions.contains(url.pathExtension.lowercased())
        }
        guard !rejected.isEmpty else { return nil }
        return "지원하지 않거나 찾을 수 없는 파일 \(rejected.count)개 제외: " + rejected.prefix(3).map(\.lastPathComponent).joined(separator: ", ")
    }
    /// One folder per tool, so clearing one never disturbs another.
    static func directory(_ name: String) throws -> URL {
        try ProcessingResults.directory(name)
    }

    /// An empty extension means the result is a folder rather than a file —
    /// `PDF를 쪽마다 PNG로` produces one — so the trailing dot has to go.
    static func outputURL(for source: URL, extension fileExtension: String, in directory: URL) -> URL {
        let stem = source.deletingPathExtension().lastPathComponent
        let name = "\(stem)-\(UUID().uuidString.prefix(6))"
        return directory.appending(path: fileExtension.isEmpty ? name : "\(name).\(fileExtension)")
    }

    /// Walks dropped folders for anything this tool accepts. Bounded on depth and
    /// count so dropping a home folder by accident cannot hang the app.
    /// How many files one batch takes.
    static let batchLimit = 500

    static func expand(_ urls: [URL], accepting extensions: Set<String>, maxDepth: Int = 3, limit: Int = batchLimit) -> (files: [URL], truncated: Bool) {
        var files: [URL] = []
        var seen = Set<String>()
        var seenDirectories = Set<String>()
        var truncated = false
        var queue: [(URL, Int)] = urls.map { ($0, 0) }
        var next = 0
        while next < queue.count {
            let (url, depth) = queue[next]
            next += 1
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                guard depth < maxDepth, seenDirectories.insert(url.resolvingSymlinksInPath().path).inserted else { continue }
                let children = (try? FileManager.default.contentsOfDirectory(
                    at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
                )) ?? []
                queue.append(contentsOf: children.sorted { $0.lastPathComponent < $1.lastPathComponent }.map { ($0, depth + 1) })
            } else if extensions.contains(url.pathExtension.lowercased()) {
                guard seen.insert(url.resolvingSymlinksInPath().path).inserted else { continue }
                if files.count >= max(0, limit) { truncated = true; break }
                files.append(url)
            }
        }
        return (files, truncated)
    }
}

// MARK: - 배치 실행

/// The engine behind 소리 다듬기, 화질 올리기, 스캔 보정 and 형식 변환.
///
/// Each of those screens is a picker panel and a grid of cards; everything
/// between — queueing, bounded concurrency, per-file progress, the estimate,
/// cancellation, saving one or all — is identical, and lives here instead of
/// four times over in `AutomationController`. The controller owns one of these
/// per tool and the views observe it directly, which also keeps forty more
/// `@Published` properties out of a class that already has ninety.
@MainActor
final class BatchToolModel: ObservableObject {
    @Published private(set) var jobs: [ToolJob] = []
    @Published var selection: Set<ToolJob.ID> = []
    @Published private(set) var isRunning = false
    @Published private(set) var status: String
    @Published private(set) var eta: TimeInterval?
    @Published var error: String?
    /// A drop that turned out to be a big folder, waiting for one confirmation.
    @Published private(set) var pendingLoad: PendingLoad?

    /// Above this many files a drop asks before it starts. A whole 다운로드
    /// folder once went in by accident: 279 documents, every PowerPoint opening
    /// in turn, until someone pressed 중단.
    static let confirmationThreshold = 30

    struct PendingLoad: Identifiable {
        let id = UUID()
        let files: [URL]
        let worker: any BatchToolWorker
        let notice: String?

        /// "PPTX 93 · DOCX 43 · TXT 37 · 그 밖 12".
        var breakdown: String {
            let counts = Dictionary(grouping: files) { $0.pathExtension.uppercased() }.mapValues(\.count)
            let sorted = counts.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            var parts = sorted.prefix(5).map { "\($0.key.isEmpty ? "확장자 없음" : $0.key) \($0.value)" }
            let rest = sorted.dropFirst(5).reduce(0) { $0 + $1.value }
            if rest > 0 { parts.append("그 밖 \(rest)") }
            return parts.joined(separator: " · ")
        }
    }

    /// Names the temporary folder and the `UserDefaults` key for the last save
    /// location, so two tools never fight over either.
    let name: String
    private let idleStatus: String
    private var task: Task<Void, Never>?
    private var estimator = ToolETA()
    private var etaUpdatedAt = Date.distantPast
    private var lastWorker: (any BatchToolWorker)?
    private let history: ToolHistory
    private let resultDirectory: URL?

    init(name: String, idleStatus: String, history: ToolHistory? = nil, resultDirectory: URL? = nil) {
        self.name = name
        self.idleStatus = idleStatus
        self.status = idleStatus
        self.history = history ?? .shared
        self.resultDirectory = resultDirectory
    }

    // MARK: 상태

    var progressValue: Double {
        guard !jobs.isEmpty else { return 0 }
        let settled = jobs.filter { $0.isFinished || $0.isFailed }.count
        let running = jobs.reduce(0.0) { total, job in
            if case .working(let fraction) = job.state { return total + fraction }
            return total
        }
        return min(1, (Double(settled) + running) / Double(jobs.count))
    }

    var failedCount: Int { jobs.filter { if case .failed = $0.state { true } else { false } }.count }
    var cancelledCount: Int { jobs.filter { if case .skipped = $0.state { true } else { false } }.count }
    var countText: String {
        "완료 \(jobs.filter(\.isFinished).count) · 실패 \(failedCount) · 취소/제외 \(cancelledCount) / \(jobs.count)개"
    }

    func retryFailed() {
        guard !isRunning, failedCount > 0, let worker = lastWorker else { return }
        error = nil
        start(worker, keepingCompleted: true)
    }

    /// After 중단: runs what never finished — stopped, never started, failed —
    /// under the settings the batch started with. Finished files are kept as
    /// they are rather than done again.
    var canResume: Bool { !isRunning && cancelledCount > 0 && lastWorker != nil }

    func resumeRemaining() {
        guard canResume, let worker = lastWorker else { return }
        error = nil
        start(worker, keepingCompleted: true, resumingCancelled: true)
    }


    var etaText: String {
        guard isRunning, let eta else { return "" }
        return ToolETA.text(eta)
    }

    var hasFinished: Bool { jobs.contains(where: \.isFinished) }
    var selectedFinishedCount: Int { jobs.filter { selection.contains($0.id) && $0.isFinished }.count }
    var canRerun: Bool { !isRunning && !jobs.isEmpty }

    var lastSaveFolder: URL? {
        get { UserDefaults.standard.string(forKey: "\(name)SaveFolder").map { URL(fileURLWithPath: $0) } }
        set { UserDefaults.standard.set(newValue?.path, forKey: "\(name)SaveFolder") }
    }

    // MARK: 넣기

    /// Replaces the list rather than appending: every one of these tools has a
    /// settings panel above the grid, and mixing files run under two different
    /// settings into one grid makes the before/after numbers meaningless.
    ///
    /// - Parameter expanded: The caller already walked the dropped folders
    ///   (형식 변환 does, to pick a format). Filtered here rather than walked a
    ///   second time.
    func load(_ urls: [URL], worker: any BatchToolWorker, expanded: (files: [URL], truncated: Bool)? = nil) {
        guard !isRunning else {
            error = "처리 중입니다. 끝나거나 중단한 뒤에 넣어 주세요."
            return
        }
        let (files, truncated): ([URL], Bool)
        if let walked = expanded {
            // Filter to this target first, then cap: the caller's walk counted
            // files this target does not take.
            let accepted = walked.files.filter { worker.accepts.contains($0.pathExtension.lowercased()) }
            files = Array(accepted.prefix(ToolWorkspace.batchLimit))
            truncated = accepted.count > ToolWorkspace.batchLimit || walked.truncated
        } else {
            (files, truncated) = ToolWorkspace.expand(urls, accepting: worker.accepts)
        }
        guard !files.isEmpty else {
            error = "이 도구가 다룰 수 있는 파일이 없습니다."
            return
        }
        let notice = truncated ? "한 번에 500개까지만 처리합니다. 나머지는 다시 넣어 주세요." : ToolWorkspace.rejectionMessage(urls, accepting: worker.accepts)
        if files.count > Self.confirmationThreshold {
            pendingLoad = PendingLoad(files: files, worker: worker, notice: notice)
            return
        }
        begin(files, worker: worker, notice: notice)
    }

    func confirmPendingLoad() {
        guard let pending = pendingLoad else { return }
        pendingLoad = nil
        guard !isRunning else { return }
        begin(pending.files, worker: pending.worker, notice: pending.notice)
    }

    func cancelPendingLoad() { pendingLoad = nil }

    private func begin(_ files: [URL], worker: any BatchToolWorker, notice: String?) {
        error = notice
        jobs = files.map { ToolJob(source: $0) }
        selection.removeAll()
        start(worker)
    }

    /// Runs whatever is already on screen again, under the current settings.
    func rerun(_ worker: any BatchToolWorker) {
        guard canRerun else { return }
        for index in jobs.indices {
            jobs[index].state = .waiting
            jobs[index].output = nil
            jobs[index].note = nil
            jobs[index].headline = ""
        }
        error = nil
        start(worker)
    }

    private func start(_ worker: any BatchToolWorker, keepingCompleted: Bool = false, resumingCancelled: Bool = false) {
        // A rerun is a new historical result, not a mutation of the previous one.
        selection.removeAll()
        jobs = jobs.map { old in
            if keepingCompleted {
                if case .failed = old.state { return ToolJob(source: old.source) }
                if resumingCancelled, old.isCancelled { return ToolJob(source: old.source) }
                return old
            }
            return ToolJob(source: old.source)
        }
        lastWorker = worker
        let total = jobs.count
        estimator = ToolETA()
        eta = nil
        isRunning = true
        status = "\(total)개를 확인하고 있습니다."

        task = Task { [weak self] in
            guard let self else { return }
            let directory: URL
            do {
                directory = try self.resultDirectory ?? ToolWorkspace.directory(self.name)
            } catch {
                self.error = "작업 폴더를 만들지 못했습니다: \(error.localizedDescription)"
                self.isRunning = false
                self.task = nil
                return
            }
            await self.inspectAll(worker)
            await self.runAll(worker, directory: directory)
            self.finish(total: total)
        }
    }

    /// Headers only, before any real work: this is what makes the estimate
    /// size-aware instead of a file count.
    private func inspectAll(_ worker: any BatchToolWorker) async {
        for index in jobs.indices {
            if Task.isCancelled { return }
            let job = jobs[index]
            guard job.state == .waiting else { continue }
            do {
                let info = try await worker.inspect(job.source)
                update(at: index) { $0.detail = info.detail }
                estimator.add(id: job.id, bucket: job.source.pathExtension.lowercased(), estimate: info.estimatedSeconds)
            } catch is CancellationError {
                // 중단이지 이 파일의 실패가 아니다. `finish`가 시작하지 않은 것으로 정리한다.
                return
            } catch {
                update(at: index) { $0.state = .failed(Self.message(for: error)) }
            }
        }
        refreshETA(force: true)
        status = "\(jobs.count)개를 처리하고 있습니다."
    }

    private func runAll(_ worker: any BatchToolWorker, directory: URL) async {
        // Stopped while the headers were being read: start nothing.
        guard !Task.isCancelled else { return }
        let pending = jobs.indices.filter { jobs[$0].state == .waiting }
        let limit = max(1, worker.concurrency)
        await withTaskGroup(of: Void.self) { group in
            var next = 0
            while next < min(limit, pending.count) {
                let index = pending[next]
                next += 1
                group.addTask { await self.runOne(at: index, worker: worker, directory: directory) }
            }
            while await group.next() != nil {
                guard !Task.isCancelled, next < pending.count else { continue }
                let index = pending[next]
                next += 1
                group.addTask { await self.runOne(at: index, worker: worker, directory: directory) }
            }
        }
    }

    private func runOne(at index: Int, worker: any BatchToolWorker, directory: URL) async {
        guard jobs.indices.contains(index) else { return }
        let job = jobs[index]
        let identifier = job.id
        let destination = ToolWorkspace.outputURL(
            for: job.source, extension: worker.outputExtension(for: job.source), in: directory
        )
        let started = Date()
        update(at: index) { $0.state = .working(0) }
        let throttle = ProgressThrottle()
        do {
            let outcome = try await worker.run(job.source, to: destination) { [weak self] fraction in
                guard throttle.accept(fraction) else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard self.jobs.indices.contains(index), self.jobs[index].id == identifier else { return }
                    // Unstructured hops can land after the file has finished;
                    // without the guard a late report flips a done card back to
                    // 처리 중.
                    self.update(at: index) {
                        if case .working = $0.state { $0.state = .working(fraction) }
                    }
                    self.refreshETA()
                }
            }
            update(at: index) {
                $0.output = outcome.output
                $0.detail = outcome.detail
                $0.headline = outcome.headline
                $0.note = outcome.note
                $0.state = .done
            }
            estimator.finish(id: identifier, actual: Date().timeIntervalSince(started))
        } catch is CancellationError {
            update(at: index) { $0.state = .skipped("중단했습니다.") }
            estimator.drop(id: identifier)
        } catch {
            update(at: index) { $0.state = .failed(Self.message(for: error)) }
            estimator.drop(id: identifier)
        }
        // Written once, when the batch ends. A 300-file batch used to rewrite
        // the whole archive on the main thread 300 times.
        history.record(historyEntry(for: jobs[index], settings: worker.historySettings), deferringSave: true)
        refreshETA(force: true)
    }

    private func historyEntry(for job: ToolJob, settings: String) -> ToolHistoryEntry {
        .init(id: job.id, tool: name, source: job.source, output: job.output,
              saveName: saveName(for: job), settings: settings,
              detail: "\(job.detail) · \(job.statusText)", succeeded: job.isFinished,
              cancelled: job.isCancelled ? true : nil)
    }

    private func finish(total: Int) {
        for index in jobs.indices {
            if case .waiting = jobs[index].state { jobs[index].state = .skipped("중단했습니다.") }
        }
        // Stopped files are left out here. One that never started leaves
        // nothing to remember — it is where it was and can simply go in again;
        // recording those as failures once buried 지난 내역 under 269 rows from
        // a single 중단. One stopped mid-run was already recorded, as stopped,
        // by `runOne`. This call also writes what `runOne` deferred.
        let settings = lastWorker?.historySettings ?? name
        history.record(jobs.filter { !$0.isCancelled }.map { historyEntry(for: $0, settings: settings) })
        let succeeded = jobs.filter(\.isFinished).count
        if Task.isCancelled {
            status = "요청을 취소했습니다. 이미 계산 중인 AI 파일은 마무리 후 자원을 반납합니다."
        } else if succeeded == total {
            status = "\(succeeded)개를 마쳤습니다."
        } else {
            status = "\(succeeded)/\(total)개를 마쳤습니다."
        }
        isRunning = false
        eta = nil
        task = nil
    }

    func stop() {
        guard isRunning else { return }
        status = "중단하는 중"
        task?.cancel()
        // ffmpeg and the Python runners are the only helpers here that live long
        // enough to need chasing.
        // Workers already have per-process/request cancellation handlers.
    }

    func clear() {
        guard !isRunning else { return }
        jobs = []
        selection.removeAll()
        error = nil
        status = idleStatus
    }

    func report(_ text: String) { status = text }

    func toggleSelection(_ id: ToolJob.ID) {
        if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
    }

    func selectAllFinished() { selection = Set(jobs.filter(\.isFinished).map(\.id)) }

    func clearSelection() { selection.removeAll() }

    /// Removes only generated scratch results and their cards. Source files are
    /// never touched; every selected item can be recreated by running it again.
    func deleteSelected() {
        guard !isRunning, !selection.isEmpty else { return }
        let removing = jobs.filter { selection.contains($0.id) }
        for output in removing.compactMap(\.output) { try? FileManager.default.removeItem(at: output) }
        jobs.removeAll { selection.contains($0.id) }
        let count = selection.count
        selection.removeAll()
        status = "선택한 \(count)개 결과를 삭제했습니다. 원본은 그대로입니다."
    }

    private func update(at index: Int, _ change: (inout ToolJob) -> Void) {
        guard jobs.indices.contains(index) else { return }
        change(&jobs[index])
    }

    /// Throttled: several files can report at once and republishing the estimate
    /// on every one of them makes the whole screen flicker.
    private func refreshETA(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(etaUpdatedAt) >= 0.25 else { return }
        etaUpdatedAt = now
        eta = estimator.isEmpty ? nil : estimator.remainingSeconds
    }

    /// `AgentError` already carries a Korean sentence; anything else would show
    /// its English `NSError` description, so it gets a plain fallback.
    private static func message(for error: any Error) -> String {
        if let agent = error as? AgentError { return agent.errorDescription ?? "처리하지 못했습니다." }
        return error.localizedDescription
    }

    // MARK: 저장

    func saveName(for job: ToolJob) -> String {
        let stem = job.source.deletingPathExtension().lastPathComponent
        let suffix = lastWorker?.saveSuffix ?? name
        let ext = job.output?.pathExtension ?? job.source.pathExtension
        return ext.isEmpty ? "\(stem)-\(suffix)" : "\(stem)-\(suffix).\(ext)"
    }

    func save(_ job: ToolJob) {
        guard let output = job.output else {
            error = "결과 파일을 찾지 못했습니다."
            return
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: output.path, isDirectory: &isDirectory) else {
            error = "결과 파일이 이동되었거나 없습니다."; return
        }
        let url: URL
        if isDirectory.boolValue {
            let panel = NSOpenPanel()
            panel.title = "결과 폴더를 저장할 위치 선택"
            panel.canChooseDirectories = true; panel.canChooseFiles = false
            panel.allowsMultipleSelection = false; panel.prompt = "저장"
            panel.directoryURL = lastSaveFolder
            guard panel.runModal() == .OK, let folder = panel.url else { return }
            url = CompressionWorkspace.uniqueURL(in: folder, name: saveName(for: job))
        } else {
            let panel = NSSavePanel()
            panel.title = "결과 저장"; panel.nameFieldStringValue = saveName(for: job)
            panel.directoryURL = lastSaveFolder
            guard panel.runModal() == .OK, let selected = panel.url else { return }
            url = selected
        }
        do {
            try LocalFileStorage.copyPreservingDestination(output, to: url)
            history.markSaved(id: job.id, at: url)
            lastSaveFolder = url.deletingLastPathComponent()
            status = "저장했습니다: \(url.lastPathComponent)"
        } catch {
            self.error = "저장하지 못했습니다: \(error.localizedDescription)"
        }
    }

    func saveAll() {
        save(jobs.filter(\.isFinished), title: "결과를 저장할 폴더 선택")
    }

    func saveSelected() {
        save(jobs.filter { selection.contains($0.id) && $0.isFinished }, title: "선택한 결과를 저장할 폴더 선택")
    }

    private func save(_ finished: [ToolJob], title: String) {
        guard !finished.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "저장"
        if let folder = lastSaveFolder { panel.directoryURL = folder }
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        var saved = 0
        for job in finished {
            guard let output = job.output else { continue }
            // Two files from different folders can share a name, and a batch save
            // must not have the second silently replace the first.
            let target = CompressionWorkspace.uniqueURL(in: directory, name: saveName(for: job))
            do {
                try FileManager.default.copyItem(at: output, to: target)
                history.markSaved(id: job.id, at: target)
                saved += 1
            } catch {
                self.error = "저장하지 못했습니다: \(error.localizedDescription)"
            }
        }
        lastSaveFolder = directory
        status = "\(saved)개를 저장했습니다: \(directory.lastPathComponent)"
        NSWorkspace.shared.activateFileViewerSelecting([directory])
    }

    func copy(_ job: ToolJob) {
        guard let output = job.output else {
            error = "결과 파일을 찾지 못했습니다."
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([output as NSURL])
        status = "클립보드에 복사했습니다: \(job.source.lastPathComponent)"
    }

    func reveal(_ job: ToolJob) {
        guard let output = job.output else { return }
        NSWorkspace.shared.activateFileViewerSelecting([output])
    }
}
