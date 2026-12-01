import Foundation
import AppKit
import ImageIO
import PDFKit
import UniformTypeIdentifiers
#if canImport(Testing)
import Testing
@testable import SeoulLocalAgent

/// 파일 도구 감사(2026-12)에서 고친 것들의 회귀 시험.
@Suite("파일 도구 감사 회귀")
struct FileToolAuditTests {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "file-tool-audit-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func inputs(_ count: Int, in directory: URL) throws -> [URL] {
        try (0 ..< count).map { index in
            let url = directory.appending(path: "입력-\(index).png")
            try Data("fixture".utf8).write(to: url)
            return url
        }
    }

    @MainActor
    private func settle(_ model: BatchToolModel) async throws {
        for _ in 0 ..< 300 {
            if !model.isRunning { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("배치가 제한 시간 내에 끝나지 않았습니다.")
    }

    // MARK: 중단과 내역

    @Test("중단한 배치: 시작하지 않은 파일은 내역에 남지 않고, 돌던 파일은 실패가 아닌 중단으로 남는다")
    @MainActor
    func cancellationIsNotFailure() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = try inputs(6, in: root)
        let history = ToolHistory(directory: root)
        let model = BatchToolModel(name: "Audit", idleStatus: "대기", history: history, resultDirectory: root)
        model.load(files, worker: SlowWorker(delay: 400, concurrency: 1))
        for _ in 0 ..< 200 where !model.jobs.contains(where: { if case .working = $0.state { true } else { false } }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        model.stop()
        try await settle(model)
        #expect(model.cancelledCount == 6)
        let restored = ToolHistory(directory: root).entries
        #expect(restored.count == 1)
        #expect(restored.allSatisfy { $0.wasCancelled && !$0.isFailure })
    }

    @Test("중단 뒤 남은 것 이어서: 끝난 파일은 다시 하지 않는다")
    @MainActor
    func resumeRunsOnlyRemaining() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = try inputs(4, in: root)
        let counter = RunCounter()
        let model = BatchToolModel(name: "Resume", idleStatus: "대기", history: ToolHistory(directory: root), resultDirectory: root)
        model.load(files, worker: SlowWorker(delay: 150, concurrency: 1, counter: counter))
        for _ in 0 ..< 400 where !model.jobs.contains(where: \.isFinished) {
            try await Task.sleep(for: .milliseconds(5))
        }
        model.stop()
        try await settle(model)
        let finished = Set(model.jobs.filter(\.isFinished).map(\.id))
        #expect(!finished.isEmpty)
        #expect(model.canResume)
        model.resumeRemaining()
        try await settle(model)
        #expect(model.jobs.allSatisfy { $0.isFinished })
        #expect(finished.isSubset(of: Set(model.jobs.map { $0.id })))
        for file in files { #expect(await counter.count(file.lastPathComponent) == 1) }
        #expect(!model.canResume)
    }

    @Test("30개를 넘는 드롭은 확인한 뒤에만 시작한다")
    @MainActor
    func largeDropAsksFirst() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = try inputs(BatchToolModel.confirmationThreshold + 1, in: root)
        let model = BatchToolModel(name: "Large", idleStatus: "대기", history: ToolHistory(directory: root), resultDirectory: root)
        model.load([root], worker: SlowWorker(delay: 1, concurrency: 4))
        #expect(!model.isRunning)
        #expect(model.jobs.isEmpty)
        let pending = try #require(model.pendingLoad)
        #expect(pending.files.count == files.count)
        #expect(pending.breakdown == "PNG \(files.count)")
        model.cancelPendingLoad()
        #expect(model.pendingLoad == nil && model.jobs.isEmpty)
        model.load([root], worker: SlowWorker(delay: 1, concurrency: 4))
        model.confirmPendingLoad()
        try await settle(model)
        #expect(model.jobs.count == files.count && model.jobs.allSatisfy { $0.isFinished })
        model.load(Array(files.prefix(BatchToolModel.confirmationThreshold)), worker: SlowWorker(delay: 1, concurrency: 4))
        #expect(model.pendingLoad == nil)
        try await settle(model)
    }

    @Test("이전 형식의 '중단했습니다' 기록은 실패가 아닌 중단으로 읽고, 도구별 상한을 지킨다")
    @MainActor
    func legacyHistoryAndLimit() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "a.pptx")
        let legacy = """
        [{"id":"\(UUID().uuidString)","date":0,"tool":"Convert","source":"\(source.absoluteString)","saveName":"a","settings":"PDF로 · 화질 90%","detail":"PPTX · 중단했습니다.","succeeded":false},
         {"id":"\(UUID().uuidString)","date":0,"tool":"Convert","source":"\(source.absoluteString)","saveName":"a","settings":"PDF로","detail":"PPTX · LibreOffice 오류","succeeded":false}]
        """
        try Data(legacy.utf8).write(to: root.appending(path: "tool-history.json"))
        let history = ToolHistory(directory: root)
        #expect(history.entries.count == 2)
        #expect(history.entries.filter { $0.wasCancelled }.count == 1)
        #expect(history.entries.filter { $0.isFailure }.count == 1)
        history.record((0 ..< ToolHistory.limitPerTool + 5).map { index in
            .init(id: UUID(), tool: "Convert", source: source, saveName: "a", settings: "s", detail: "\(index)", succeeded: true)
        } + [.init(id: UUID(), tool: "Compress", source: source, saveName: "a", settings: "s", detail: "c", succeeded: true)])
        #expect(history.entries.filter { $0.tool == "Convert" }.count == ToolHistory.limitPerTool)
        #expect(history.entries.contains { $0.tool == "Compress" })
        #expect(ToolHistory(directory: root).entries.count == ToolHistory.limitPerTool + 1)
    }

    @Test("미룬 저장은 flush 한 번으로 디스크에 남는다")
    @MainActor
    func deferredSaveFlushes() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = ToolHistory(directory: root)
        history.record(.init(id: UUID(), tool: "Convert", source: root, saveName: "a", settings: "s", detail: "d", succeeded: true),
                       deferringSave: true)
        #expect(ToolHistory(directory: root).entries.isEmpty)
        history.flush()
        #expect(ToolHistory(directory: root).entries.count == 1)
    }

    // MARK: 형식 변환

    @Test("화질은 그것이 의미 있는 형식에만 붙는다")
    func qualityOnlyWhereItApplies() {
        #expect(ConversionTarget.jpeg.usesQuality && ConversionTarget.heic.usesQuality && ConversionTarget.webp.usesQuality)
        #expect(!ConversionTarget.png.usesQuality && !ConversionTarget.tiff.usesQuality && !ConversionTarget.imageToPDF.usesQuality)
        #expect(FileConverter(request: ConversionRequest(target: .officeToPDF, quality: 0.9)).historySettings == "PDF로")
        #expect(FileConverter(request: ConversionRequest(target: .jpeg, quality: 0.8)).historySettings == "JPEG · 화질 80%")
    }

    @Test("LibreOffice 프로필·임시 폴더: 시험은 앱의 것을 건드리지 않고, 주소는 끝에 / 없이 왕복한다")
    func officeProfileLocation() throws {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].path
        #expect(!FileConverter.officeRoot.path.hasPrefix(appSupport))
        #expect(FileConverter.officeScratchRoot.path.hasPrefix(FileConverter.officeRoot.path))
        #expect(!FileConverter.officeScratchRoot.path.contains("ProcessingResults"))
        let argument = FileConverter.officeProfileArgument(FileConverter.officeProfileURL)
        let encoded = String(argument.dropFirst("-env:UserInstallation=".count))
        #expect(!encoded.hasSuffix("/"))
        #expect(try #require(URL(string: encoded)).path == FileConverter.officeProfileURL.path)
    }

    @Test("서명·워터마크를 넣는 동안에는 되돌리기·닫기·편집을 받지 않는다")
    @MainActor
    func pdfEditorRefusesWhileBusy() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "문서.pdf")
        var box = CGRect(x: 0, y: 0, width: 200, height: 300)
        let context = try #require(CGContext(url as CFURL, mediaBox: &box, nil))
        for _ in 0 ..< 3 { context.beginPDFPage(nil); context.endPDFPage() }
        context.closePDF()
        let model = PDFEditorModel()
        model.open([url])
        model.selection = [0]
        model.deleteSelected()
        #expect(model.pageCount == 2 && model.canUndo)
        model.watermark(PDFWatermark(), scope: .all)
        #expect(model.isBusy && !model.canUndo)
        model.undo()
        model.close()
        #expect(model.pageCount == 2 && model.document != nil)
        for _ in 0 ..< 400 where model.isBusy { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!model.isBusy && model.error == nil)
        #expect(model.pageCount == 2)
        model.undo()
        #expect(model.pageCount == 2) // the watermark step
        model.undo()
        #expect(model.pageCount == 3) // the deletion
    }

    @Test("세워 찍은 HEIC도 WebP로 바뀌고, 방향이 픽셀에 들어간다")
    func heicToWebPUpright() async throws {
        guard ImageOutputFormat.cwebpPath != nil else { return }
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "세로.heic")
        try writeImage(width: 200, height: 100, to: source, type: .heic, orientation: 6)
        let destination = root.appending(path: "결과.webp")
        let outcome = try await FileConverter(request: ConversionRequest(target: .webp, quality: 0.8))
            .run(source, to: destination) { _ in }
        let image = try #require(CGImageSourceCreateWithURL(outcome.output as CFURL, nil)
            .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        #expect(image.width == 100 && image.height == 200)
    }

    // MARK: 돌아간 PDF 쪽

    @Test("/Rotate 90인 쪽도 PNG·문서 인식·용량 줄이기에서 비지 않는다")
    func rotatedPagesRender() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try rotatedPDF(in: root)
        let document = try #require(PDFDocument(url: url))
        let page = try #require(document.page(at: 0))
        #expect(PDFPageRenderer.displayedSize(of: page) == CGSize(width: 300, height: 600))
        let image = try #require(PDFPageRenderer.render(page, scale: 1, grayscale: true))
        #expect(image.width == 300 && image.height == 600)
        #expect(darkPixels(image) > 25_000)
        let scan = try #require(DocumentRecognizer.render(page, scale: 1))
        #expect(darkPixels(scan) > 25_000)

        let raster = root.appending(path: "raster.pdf")
        #expect(PDFCompressor.rasterize(document, to: raster, dpi: 72, quality: 0.8))
        let rebuilt = try #require(PDFDocument(url: raster)?.page(at: 0))
        #expect(PDFPageRenderer.displayedSize(of: rebuilt) == CGSize(width: 300, height: 600))
        #expect(darkPixels(try #require(PDFPageRenderer.render(rebuilt, scale: 1, grayscale: true))) > 25_000)

        let filtered = root.appending(path: "filtered.pdf")
        #expect(PDFCompressor.applyFilter(url, to: filtered, quality: 0.6, maxPixel: 1600, resolution: 150))
        let kept = try #require(PDFDocument(url: filtered)?.page(at: 0))
        let upright = try #require(PDFPageRenderer.render(kept, scale: 1, grayscale: true))
        #expect(upright.width == 300 && upright.height == 600)
        #expect(darkPixels(upright) > 25_000)
    }

    // MARK: 프린트

    @Test("흑백만 바꾸면 미리보기 파일을 다시 만들지 않는다")
    func grayscaleKeepsComposition() {
        var options = PrintOptions()
        let before = options.previewSignature
        options.grayscale.toggle()
        #expect(options.previewSignature == before)
    }

    @Test("참고문헌 판정은 같은 파일이면 한 번만 구한다")
    func referencePlanIsCached() throws {
        let url = try PrintingTests.makePDF(pages: 3)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let first = ReferencePlanCache.shared.plan(for: url)
        let second = ReferencePlanCache.shared.plan(for: url)
        #expect(first.summary == second.summary)
        #expect(first.omittedPages == second.omittedPages)
    }

    @Test("큰 HEIC 사진은 300dpi로 줄여 담아 PDF가 원본 픽셀만큼 커지지 않는다")
    func heicPrintIsDownscaled() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "사진.heic")
        try writeImage(width: 4800, height: 3600, to: source, type: .heic, orientation: 1)
        let prepared = try await PrintPreparation.prepare(source, paper: "A4")
        defer { try? FileManager.default.removeItem(at: prepared.pdf) }
        #expect(prepared.pageCount == 1)
        #expect(prepared.note.hasPrefix("4800×3600"))
        // A4 at 300 dpi is 3509 px on the long edge, carried as JPEG.
        let images = embeddedImages(in: prepared.pdf)
        #expect(images.count == 1)
        #expect(images.allSatisfy { max($0.width, $0.height) <= 3509 && $0.filter == "DCTDecode" })
    }

    private func embeddedImages(in url: URL) -> [(width: Int, height: Int, filter: String)] {
        guard let page = CGPDFDocument(url as CFURL)?.page(at: 1), let dictionary = page.dictionary else { return [] }
        var resources: CGPDFDictionaryRef?
        var objects: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources), let resources,
              CGPDFDictionaryGetDictionary(resources, "XObject", &objects), let objects else { return [] }
        var found: [(width: Int, height: Int, filter: String)] = []
        CGPDFDictionaryApplyBlock(objects, { _, value, _ in
            var stream: CGPDFStreamRef?
            guard CGPDFObjectGetValue(value, .stream, &stream), let stream,
                  let info = CGPDFStreamGetDictionary(stream) else { return true }
            var width: CGPDFInteger = 0, height: CGPDFInteger = 0
            var name: UnsafePointer<CChar>?
            guard CGPDFDictionaryGetInteger(info, "Width", &width), CGPDFDictionaryGetInteger(info, "Height", &height) else { return true }
            let filter = CGPDFDictionaryGetName(info, "Filter", &name) ? name.map { String(cString: $0) } ?? "" : ""
            found.append((width, height, filter))
            return true
        }, nil)
        return found
    }

    @Test("프린터를 고르기 전에는 기본 프린터에만 경고가 붙는다")
    @MainActor
    func alertsBelongToDefaultPrinter() throws {
        let suite = "print-alerts-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = HomeServerStore(directory: FileManager.default.temporaryDirectory.appending(path: suite))
        let model = PrintModel(store: store, defaults: defaults)
        model.apply(.init(output: """
        @@PRINTERS@@
        printer A is idle.  enabled since today
        printer B is idle.  enabled since today
        system default destination: B
        @@ALERTS@@
        media-empty-error
        """, host: "test-host"))
        #expect(model.printers.first { $0.name == "A" }?.reasons.isEmpty == true)
        #expect(model.printers.first { $0.name == "B" }?.reasons == ["media-empty-error"])
    }

    // MARK: 도우미

    private func rotatedPDF(in root: URL) throws -> URL {
        let url = root.appending(path: "rotated.pdf")
        var box = CGRect(x: 0, y: 0, width: 600, height: 300)
        let context = try #require(CGContext(url as CFURL, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 100, height: 300))
        context.endPDFPage()
        context.closePDF()
        let document = try #require(PDFDocument(url: url))
        document.page(at: 0)?.rotation = 90
        #expect(document.write(to: url))
        return url
    }

    private func darkPixels(_ image: CGImage) -> Int {
        let width = image.width, height = image.height
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return 0 }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return 0 }
        let bytes = data.bindMemory(to: UInt8.self, capacity: width * height)
        return (0 ..< width * height).reduce(0) { $0 + (bytes[$1] < 128 ? 1 : 0) }
    }

    private func writeImage(width: Int, height: Int, to url: URL, type: UTType, orientation: Int) throws {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width / 3, height: height / 2))
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
    }
}

private actor RunCounter {
    private var counts: [String: Int] = [:]
    func record(_ name: String) { counts[name, default: 0] += 1 }
    func count(_ name: String) -> Int { counts[name] ?? 0 }
}

private struct SlowWorker: BatchToolWorker {
    var delay: Int
    var concurrency: Int
    var counter: RunCounter?
    var accepts: Set<String> { ["png"] }
    var saveSuffix: String { "audit" }
    func outputExtension(for source: URL) -> String { "png" }
    func inspect(_ source: URL) async throws -> ToolJobInfo { .init(detail: "fixture", estimatedSeconds: 0.1) }
    func run(_ source: URL, to destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> ToolOutcome {
        try await Task.sleep(for: .milliseconds(delay))
        await counter?.record(source.lastPathComponent)
        return .init(output: source, detail: "fixture", headline: "완료")
    }
}
#endif
