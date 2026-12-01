import Foundation
import AppKit
import PDFKit

/// The state behind the PDF 편집 screen.
///
/// Not a `BatchToolModel`: every other file tool in this app is "files in,
/// files out", but this one is a single document being worked on, with a
/// selection, an undo stack and no queue at all. Sharing the batch engine would
/// have meant bending both.
@MainActor
final class PDFEditorModel: ObservableObject {
    @Published private(set) var document: PDFDocument?
    @Published private(set) var sourceName = ""
    @Published private(set) var summary = ""
    // Deliberately terse: the empty state below already spells out what to do,
    // and saying it twice on one screen reads as a stutter.
    @Published private(set) var status = "PDF를 열면 쪽을 고르고 정리할 수 있습니다."
    @Published var selection: Set<Int> = []
    @Published var error: String?
    @Published private(set) var isBusy = false
    /// Bumped on every change. `PDFDocument` is a reference type whose pages
    /// mutate in place, so nothing else would tell SwiftUI to redraw a thumbnail
    /// after a rotation.
    @Published private(set) var revision = 0
    /// Set when a dropped file turned out to be locked; the view puts up a sheet.
    @Published var passwordPrompt: URL?
    private struct PendingOpen {
        var urls: [URL]
        var appending: Bool
        var passwords: [URL: String] = [:]
    }
    private var pendingOpen: PendingOpen?

    private var undoStack = BoundedUndoHistory(byteLimit: 120 * 1024 * 1024, countLimit: 8)
    /// Eight steps, and nothing over 120 MB is kept: a snapshot is the whole
    /// file, and a scanned textbook would otherwise fill memory with history.

    var pageCount: Int { document?.pageCount ?? 0 }
    var isEmpty: Bool { document == nil }
    /// Not while a 서명·워터마크 run is going: its undo step is already on the
    /// stack, and popping it mid-run would leave the run to discard another.
    var canUndo: Bool { !undoStack.isEmpty && !isBusy }
    var hasSelection: Bool { !selection.isEmpty }

    var selectionText: String {
        guard !selection.isEmpty else { return "고른 쪽 없음" }
        return "\(selection.count)쪽 선택"
    }

    // MARK: 열기

    /// A 서명·워터마크 run is redrawing the document off the main thread.
    /// Anything that would change or replace it now is turned away rather
    /// than raced: the run's undo step and its result both assume the document
    /// it started from.
    private func refusedWhileBusy() -> Bool {
        guard isBusy else { return false }
        status = "서명·워터마크를 넣는 중입니다. 끝난 뒤에 다시 해 주세요."
        return true
    }

    func open(_ urls: [URL], password: String? = nil) {
        guard !refusedWhileBusy() else { return }
        let pdfs = urls.filter { $0.pathExtension.lowercased() == "pdf" }
        guard !pdfs.isEmpty else {
            error = "PDF 파일만 넣을 수 있습니다."
            return
        }
        var request = PendingOpen(urls: pdfs, appending: false)
        if let password { request.passwords = Dictionary(uniqueKeysWithValues: Set(pdfs).map { ($0, password) }) }
        completeOpen(request)
    }

    /// Adds more pages to what is already open, which is the other half of
    /// "합치기" — the first drop opens, every drop after appends.
    func append(_ urls: [URL]) {
        guard !refusedWhileBusy() else { return }
        guard document != nil else {
            open(urls)
            return
        }
        let pdfs = urls.filter { $0.pathExtension.lowercased() == "pdf" }
        guard !pdfs.isEmpty else {
            error = "PDF 파일만 붙일 수 있습니다."
            return
        }
        completeOpen(PendingOpen(urls: pdfs, appending: true))
    }

    func unlockPendingDocument(password: String) {
        guard !refusedWhileBusy() else { return }
        guard var request = pendingOpen, let url = passwordPrompt else { return }
        request.passwords[url] = password
        completeOpen(request)
    }

    func cancelPendingOpen() {
        pendingOpen = nil
        passwordPrompt = nil
    }

    /// Keep the entire ordered batch until every password is supplied. Nothing
    /// already open is replaced or appended while one file is still locked.
    private func completeOpen(_ request: PendingOpen) {
        do {
            var documents: [PDFDocument] = []
            for url in request.urls {
                do {
                    documents.append(try PDFToolbox.load(url, password: request.passwords[url]))
                } catch {
                    if PDFDocument(url: url)?.isLocked == true {
                        pendingOpen = request
                        passwordPrompt = url
                        self.error = request.passwords[url] == nil ? nil : "암호가 맞지 않습니다. 다시 입력해 주세요."
                        return
                    }
                    throw error
                }
            }
            if request.appending, let current = document {
                let before = current.pageCount
                snapshot()
                adopt(PDFToolbox.merge([current] + documents), name: sourceName)
                selection = Set(before ..< pageCount)
                status = "\(documents.reduce(0) { $0 + $1.pageCount })쪽을 뒤에 붙였습니다."
            } else {
                let merged = documents.count == 1 ? documents[0] : PDFToolbox.merge(documents)
                undoStack.removeAll()
                selection = []
                adopt(merged, name: request.urls.count == 1 ? request.urls[0].lastPathComponent : "합친 문서 \(request.urls.count)개")
                status = request.urls.count == 1
                    ? "\(request.urls[0].lastPathComponent)을(를) 열었습니다."
                    : "\(request.urls.count)개를 순서대로 합쳤습니다."
            }
            cancelPendingOpen()
        } catch {
            cancelPendingOpen()
            self.error = Self.message(for: error)
        }
    }

    private func adopt(_ new: PDFDocument, name: String) {
        document = new
        sourceName = name
        summary = PDFToolbox.describe(new)
        selection = selection.filter { $0 < new.pageCount }
        revision += 1
        error = nil
    }

    func close() {
        guard !refusedWhileBusy() else { return }
        cancelPendingOpen()
        document = nil
        sourceName = ""
        summary = ""
        selection = []
        undoStack.removeAll()
        revision += 1
        status = "PDF를 열면 쪽을 고르고 정리할 수 있습니다."
    }

    // MARK: 되돌리기

    @discardableResult
    private func snapshot() -> Bool {
        guard let data = document?.dataRepresentation(), undoStack.append(data) else {
            undoStack.removeAll()
            status = "문서가 커서 이번 편집은 되돌릴 수 없습니다. 원본은 보존됩니다."
            return false
        }
        return true
    }

    var undoBytes: Int { undoStack.bytes }

    func undo() {
        guard !refusedWhileBusy() else { return }
        guard let data = undoStack.popLast(), let restored = PDFDocument(data: data) else { return }
        adopt(restored, name: sourceName)
        status = "한 단계 되돌렸습니다."
    }

    // MARK: 쪽 정리

    func selectAll() {
        guard pageCount > 0 else { return }
        selection = Set(0 ..< pageCount)
    }

    func clearSelection() { selection = [] }

    func toggle(_ index: Int) {
        if selection.contains(index) { selection.remove(index) } else { selection.insert(index) }
    }

    func deleteSelected() {
        guard !refusedWhileBusy() else { return }
        guard let current = document, !selection.isEmpty else { return }
        guard selection.count < current.pageCount else {
            error = "모든 쪽을 지울 수는 없습니다."
            return
        }
        snapshot()
        let removed = selection.count
        adopt(PDFToolbox.removing(selection, from: current), name: sourceName)
        selection = []
        status = "\(removed)쪽을 지웠습니다."
    }

    func rotateSelected(by degrees: Int) {
        guard !refusedWhileBusy() else { return }
        guard let current = document else { return }
        let targets = selection.isEmpty ? Set(0 ..< current.pageCount) : selection
        snapshot()
        adopt(PDFToolbox.rotating(targets, by: degrees, in: current), name: sourceName)
        status = "\(targets.count)쪽을 \(degrees > 0 ? "오른쪽" : "왼쪽")으로 돌렸습니다."
    }

    func moveSelected(by offset: Int) {
        guard !refusedWhileBusy() else { return }
        guard let current = document, !selection.isEmpty else { return }
        let first = selection.min() ?? 0
        let destination = max(0, min(current.pageCount - selection.count, first + offset))
        guard destination != first else { return }
        snapshot()
        let moved = PDFToolbox.moving(selection, to: destination, in: current)
        adopt(moved.document, name: sourceName)
        selection = moved.selection
        status = "고른 쪽을 옮겼습니다."
    }

    func keepOnlySelected() {
        guard !refusedWhileBusy() else { return }
        guard let current = document, !selection.isEmpty else { return }
        snapshot()
        adopt(PDFToolbox.extracting(selection.sorted(), from: current), name: sourceName)
        selection = []
        status = "고른 쪽만 남겼습니다."
    }

    func selectRanges(_ text: String) {
        guard pageCount > 0 else { return }
        let indexes = PDFToolbox.parseRanges(text, pageCount: pageCount)
        guard !indexes.isEmpty else {
            error = "쪽 번호를 알아보지 못했습니다. `1-3, 7`처럼 적어 주세요."
            return
        }
        selection = Set(indexes)
        status = "\(indexes.count)쪽을 골랐습니다."
    }

    // MARK: 도장·워터마크

    func stamp(image url: URL, stamp: PDFStamp, scope: PDFStampScope) {
        guard let current = document, !isBusy else { return }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            error = "서명 이미지를 읽지 못했습니다."
            return
        }
        let pages = scope.indexes(pageCount: current.pageCount, selected: selection)
        guard !pages.isEmpty else {
            error = "넣을 쪽을 먼저 골라 주세요."
            return
        }
        run("서명을 넣고 있습니다.") { copy, scratch in
            _ = try PDFToolbox.stamped(copy, image: image, stamp: stamp, pages: pages, into: scratch)
        } finished: { [weak self] in
            self?.status = "\(pages.count)쪽에 서명을 넣었습니다."
        }
    }

    func watermark(_ watermark: PDFWatermark, scope: PDFStampScope) {
        guard let current = document, !isBusy else { return }
        let pages = scope.indexes(pageCount: current.pageCount, selected: selection)
        guard !pages.isEmpty else {
            error = "넣을 쪽을 먼저 골라 주세요."
            return
        }
        run("워터마크를 넣고 있습니다.") { copy, scratch in
            _ = try PDFToolbox.watermarked(copy, watermark: watermark, pages: pages, into: scratch)
        } finished: { [weak self] in
            self?.status = "\(pages.count)쪽에 워터마크를 넣었습니다."
        }
    }

    /// Both overlay operations write a whole new file, which on a big scan takes
    /// long enough that the screen has to say so.
    ///
    /// The redrawing runs off the main thread, on a private copy made from the
    /// same bytes the undo step keeps — the document on screen is never touched
    /// from another thread. It used to run inline, so the window froze and the
    /// message above never reached the screen.
    private func run(
        _ message: String,
        work: @escaping @Sendable (PDFDocument, URL) throws -> Void,
        finished: @escaping () -> Void
    ) {
        guard let current = document else { return }
        let scratch: URL
        do {
            scratch = try ToolWorkspace.directory("PDFEdit").appending(path: "작업-\(UUID().uuidString.prefix(6)).pdf")
        } catch {
            self.error = "작업 폴더를 만들지 못했습니다: \(error.localizedDescription)"
            return
        }
        isBusy = true
        status = message
        let startedAt = revision
        Task { [weak self] in
            // One frame for the busy state to reach the screen before the
            // document is serialised for undo, which still happens here.
            try? await Task.sleep(for: .milliseconds(50))
            guard let self else { return }
            defer { self.isBusy = false }
            guard self.document === current, let data = current.dataRepresentation() else {
                self.error = "PDF를 다시 그리지 못했습니다."
                return
            }
            let recordedUndo = self.undoStack.append(data)
            if !recordedUndo {
                self.undoStack.removeAll()
                self.status = "문서가 커서 이번 편집은 되돌릴 수 없습니다. 원본은 보존됩니다."
            }
            do {
                try await Task.detached(priority: .userInitiated) {
                    guard let copy = PDFDocument(data: data) else {
                        throw AgentError.processFailed("PDF를 다시 그리지 못했습니다.")
                    }
                    try work(copy, scratch)
                }.value
                // Closed or replaced while this ran: the result belongs to a
                // document that is no longer open.
                guard self.revision == startedAt, self.document === current else {
                    if recordedUndo, !self.undoStack.isEmpty { self.undoStack.removeLast() }
                    try? FileManager.default.removeItem(at: scratch)
                    self.status = "그사이 문서가 바뀌어 이번 결과는 넣지 않았습니다. 다시 시도해 주세요."
                    return
                }
                guard let result = PDFDocument(url: scratch) else {
                    throw AgentError.processFailed("다시 그린 PDF를 읽지 못했습니다.")
                }
                self.adopt(result, name: self.sourceName)
                finished()
            } catch {
                if recordedUndo, !self.undoStack.isEmpty { self.undoStack.removeLast() }
                self.error = Self.message(for: error)
            }
        }
    }

    // MARK: 저장

    func save(userPassword: String? = nil) {
        guard let current = document else { return }
        let panel = NSSavePanel()
        panel.title = userPassword == nil ? "PDF 저장" : "암호를 건 PDF 저장"
        panel.nameFieldStringValue = Self.saveName(sourceName, suffix: userPassword == nil ? "편집" : "암호")
        panel.allowedContentTypes = [.pdf]
        if let folder = lastSaveFolder { panel.directoryURL = folder }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try PDFToolbox.write(current, to: url, userPassword: userPassword)
            lastSaveFolder = url.deletingLastPathComponent()
            status = "저장했습니다: \(url.lastPathComponent)"
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            self.error = Self.message(for: error)
        }
    }

    /// 지금 편집한 것을 프린트 탭에 넘길 수 있는 파일 하나로 꺼낸다.
    ///
    /// 저장 창을 띄우지 않는다. 인쇄하려고 저장 위치를 정하게 하는 것은 한 단계를 더
    /// 시키는 일이고, 인쇄한 뒤에 그 파일이 남기를 바라는 사람도 별로 없다. 고른 쪽이
    /// 있으면 그 쪽만 나간다 — 화면에서 고른 것이 곧 인쇄할 것이라는 뜻이다.
    func fileForPrinting() -> URL? {
        guard let current = document else { return nil }
        let source = selection.isEmpty ? current : PDFToolbox.extracting(selection.sorted(), from: current)
        do {
            let directory = try ToolWorkspace.directory("Print")
            let stem = Self.saveName(sourceName, suffix: selection.isEmpty ? "인쇄" : "발췌")
            let url = CompressionWorkspace.uniqueURL(in: directory, name: stem.hasSuffix(".pdf") ? stem : "\(stem).pdf")
            try PDFToolbox.write(source, to: url)
            status = selection.isEmpty
                ? "\(current.pageCount)쪽을 프린트로 보냈습니다."
                : "고른 \(selection.count)쪽을 프린트로 보냈습니다."
            return url
        } catch {
            self.error = Self.message(for: error)
            return nil
        }
    }

    func saveSelected() {
        guard let current = document, !selection.isEmpty else { return }
        let extracted = PDFToolbox.extracting(selection.sorted(), from: current)
        let panel = NSSavePanel()
        panel.title = "고른 쪽만 저장"
        panel.nameFieldStringValue = Self.saveName(sourceName, suffix: "발췌")
        panel.allowedContentTypes = [.pdf]
        if let folder = lastSaveFolder { panel.directoryURL = folder }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try PDFToolbox.write(extracted, to: url)
            lastSaveFolder = url.deletingLastPathComponent()
            status = "\(selection.count)쪽을 저장했습니다: \(url.lastPathComponent)"
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            self.error = Self.message(for: error)
        }
    }

    /// One file per page, into a folder. What people mean by "나누기" when they
    /// have a scan of twelve separate receipts.
    func saveEachPage() {
        guard let current = document else { return }
        let panel = NSOpenPanel()
        panel.title = "쪽마다 저장할 폴더 선택"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "저장"
        if let folder = lastSaveFolder { panel.directoryURL = folder }
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        let stem = (sourceName as NSString).deletingPathExtension
        var saved = 0
        for index in 0 ..< current.pageCount {
            let single = PDFToolbox.extracting([index], from: current)
            let target = CompressionWorkspace.uniqueURL(in: directory, name: "\(stem) \(index + 1).pdf")
            if (try? PDFToolbox.write(single, to: target)) != nil { saved += 1 }
        }
        lastSaveFolder = directory
        status = "\(saved)개 파일로 나눠 저장했습니다."
        NSWorkspace.shared.activateFileViewerSelecting([directory])
    }

    var lastSaveFolder: URL? {
        get { UserDefaults.standard.string(forKey: "pdfEditSaveFolder").map { URL(fileURLWithPath: $0) } }
        set { UserDefaults.standard.set(newValue?.path, forKey: "pdfEditSaveFolder") }
    }

    static func saveName(_ source: String, suffix: String) -> String {
        let stem = (source as NSString).deletingPathExtension
        return "\(stem.isEmpty ? "문서" : stem)-\(suffix).pdf"
    }

    private static func message(for error: any Error) -> String {
        if let agent = error as? AgentError { return agent.errorDescription ?? "처리하지 못했습니다." }
        return error.localizedDescription
    }
}
