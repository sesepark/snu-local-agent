import AppKit
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers
#if canImport(Testing)
import Testing
@testable import SeoulLocalAgent

@Suite("전수 점검 회귀")
struct AuditRegressionTests {
    private func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "audit-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @MainActor private func pdf(_ name: String, pages: Int, in root: URL, password: String? = nil) throws -> URL {
        let document = PDFDocument()
        for index in 0..<pages {
            let image = NSImage(size: NSSize(width: 180 + index * 20, height: 280))
            image.lockFocus()
            NSColor.white.setFill()
            NSRect(origin: .zero, size: image.size).fill()
            ("AUDIT PAGE \(index + 1)" as NSString).draw(at: NSPoint(x: 15, y: 230), withAttributes: [.foregroundColor: NSColor.black])
            image.unlockFocus()
            document.insert(try #require(PDFPage(image: image)), at: index)
        }
        let url = root.appending(path: name)
        try PDFToolbox.write(document, to: url, userPassword: password)
        return url
    }

    @Test("여러 프로세스의 큰 표준 출력·오류 출력과 마지막 스트리밍 줄을 모두 읽는다")
    func concurrentProcessOutput() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    let data = try await ProcessRunner().run("/bin/sh", ["-c", "/usr/bin/seq 1 20000; /usr/bin/seq 1 20000 >&2"])
                    #expect(String(decoding: data, as: UTF8.self).hasSuffix("20000\n"))
                    #expect(data.count > 100_000)
                }
            }
            try await group.waitForAll()
        }
        let lines = LineCollector()
        try await ProcessRunner().runStreamingLines("/bin/sh", ["-c", "printf 'first\\rsecond\\nlast'; /usr/bin/seq 1 20000 >&2"]) { lines.append($0) }
        #expect(lines.values == ["first", "second", "last"])
        await #expect(throws: (any Error).self) { try await ProcessRunner().run("/missing-audit-executable", []) }
        await #expect(throws: (any Error).self) { try await ProcessRunner().runStreamingLines("/missing-audit-executable", []) { _ in } }
    }

    @MainActor @Test("같은 PDF를 두 번 프린트로 보내도 앞선 파일과 쪽 수를 보존한다")
    func printHandoffPreservesEarlierFile() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try pdf("audit-\(UUID().uuidString).pdf", pages: 2, in: root)
        let model = PDFEditorModel()
        model.open([source])
        let first = try #require(model.fileForPrinting())
        defer { try? FileManager.default.removeItem(at: first) }
        let original = try Data(contentsOf: first)
        model.selection = [0]
        model.deleteSelected()
        let second = try #require(model.fileForPrinting())
        defer { try? FileManager.default.removeItem(at: second) }
        #expect(first != second)
        #expect(try Data(contentsOf: first) == original)
        #expect(PDFDocument(url: first)?.pageCount == 2)
        #expect(PDFDocument(url: second)?.pageCount == 1)
    }

    @MainActor @Test("서로 다른 암호의 PDF를 열 때 전체 선택 순서와 재시도를 보존한다")
    func lockedBatchKeepsEveryFile() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try pdf("first.pdf", pages: 1, in: root)
        let second = try pdf("second.pdf", pages: 2, in: root, password: "second")
        let third = try pdf("third.pdf", pages: 3, in: root, password: "third")
        let model = PDFEditorModel()
        model.open([first, second, third])
        #expect(model.document == nil)
        #expect(model.passwordPrompt == second)
        model.unlockPendingDocument(password: "wrong")
        #expect(model.document == nil)
        #expect(model.passwordPrompt == second)
        #expect(model.error != nil)
        model.unlockPendingDocument(password: "second")
        #expect(model.passwordPrompt == third)
        model.unlockPendingDocument(password: "third")
        #expect(model.passwordPrompt == nil)
        #expect(model.error == nil)
        #expect(model.pageCount == 6)
        #expect(model.document?.page(at: 3)?.bounds(for: .mediaBox).width == 180)
        if let fixtureRoot = ProcessInfo.processInfo.environment["SEOUL_AUDIT_FIXTURE_DIR"] {
            let folder = URL(fileURLWithPath: fixtureRoot)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for url in [first, second, third] {
                try LocalFileStorage.copyPreservingDestination(url, to: folder.appending(path: url.lastPathComponent))
            }
        }
    }

    @MainActor @Test("잠긴 PDF 추가와 암호 입력 취소는 기존 편집 및 되돌리기를 보존한다")
    func lockedAppendPreservesDocument() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try pdf("first.pdf", pages: 1, in: root)
        let locked = try pdf("locked.pdf", pages: 2, in: root, password: "secret")
        let model = PDFEditorModel()
        model.open([first])
        model.append([locked])
        #expect(model.pageCount == 1)
        #expect(model.passwordPrompt == locked)
        model.cancelPendingOpen()
        #expect(model.pageCount == 1)
        model.append([locked])
        model.unlockPendingDocument(password: "secret")
        #expect(model.pageCount == 3)
        #expect(model.selection == [1, 2])
        model.undo()
        #expect(model.pageCount == 1)
    }

    @MainActor @Test("사진의 EXIF 8방향을 PDF의 실제 픽셀 방향과 크기에 반영한다")
    func imagePDFRespectsOrientation() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let context = try #require(CGContext(data: nil, width: 120, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 120, height: 60))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 35, height: 20))
        let image = try #require(context.makeImage())
        for orientation in 1...8 {
            let source = root.appending(path: "orientation-\(orientation).jpg")
            let sink = try #require(CGImageDestinationCreateWithURL(source as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(sink, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
            #expect(CGImageDestinationFinalize(sink))
            let output = root.appending(path: "orientation-\(orientation).pdf")
            _ = try FileConverter.imageToPDF(source, to: output)
            let page = try #require(PDFDocument(url: output)?.page(at: 0))
            let bounds = page.bounds(for: .mediaBox)
            #expect(bounds.width == (orientation >= 5 ? 60 : 120))
            #expect(bounds.height == (orientation >= 5 ? 120 : 60))
            // Compare the PDF pixels against ImageIO's orientation-aware decode,
            // which also catches mirrored orientations whose dimensions match.
            let decoded = try #require(CGImageSourceCreateWithURL(source as CFURL, nil))
            let reference = try #require(CGImageSourceCreateThumbnailAtIndex(decoded, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 120
            ] as CFDictionary))
            let rendered = try #require(PrintPreviewRenderer.render(output, sheet: 0, grayscale: false, maxPixel: 120))
            #expect(rendered.width == reference.width)
            #expect(rendered.height == reference.height)
            let actualMark = try redMark(in: rendered)
            let expectedMark = try redMark(in: reference)
            #expect(abs(actualMark.x - expectedMark.x) < 2)
            #expect(abs(actualMark.y - expectedMark.y) < 2)
            if let fixtureRoot = ProcessInfo.processInfo.environment["SEOUL_AUDIT_FIXTURE_DIR"] {
                let folder = URL(fileURLWithPath: fixtureRoot)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try LocalFileStorage.copyPreservingDestination(source, to: folder.appending(path: source.lastPathComponent))
                try LocalFileStorage.copyPreservingDestination(output, to: folder.appending(path: output.lastPathComponent))
            }
        }
    }

    @Test("폴더 입력은 별칭을 중복 처리하지 않고 실제 초과 파일이 있을 때만 제한을 알린다")
    func folderLimitsAndAliases() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appending(path: "a.pdf"), b = root.appending(path: "b.pdf")
        try Data().write(to: a)
        try Data().write(to: b)
        let alias = root.appending(path: "a-alias.pdf")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: a)
        let other = root.appending(path: "unsupported.txt")
        try Data().write(to: other)
        let exact = ToolWorkspace.expand([a, alias, b, other], accepting: ["pdf"], limit: 2)
        #expect(exact.files == [a, b])
        #expect(!exact.truncated)
        let exceeded = CompressionWorkspace.expand([a, alias, b], limit: 1)
        #expect(exceeded.files == [a])
        #expect(exceeded.truncated)
        let loop = root.appending(path: "loop")
        try FileManager.default.createSymbolicLink(at: loop, withDestinationURL: root)
        #expect(ToolWorkspace.expand([root, root], accepting: ["pdf"]).files.count == 2)
    }

    @Test("손상되거나 사용자가 비운 웹 공지 설정을 기본값으로 덮어쓰지 않는다")
    func webNoticeConfigurationPreservesUserFile() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "web-notices.json")
        let damaged = Data("{broken".utf8)
        try damaged.write(to: url)
        #expect(WebNoticeConfiguration.load(url: url).isEmpty)
        #expect(WebNoticeConfiguration.loadIssue(url: url) != nil)
        #expect(throws: (any Error).self) { try WebNoticeConfiguration.save(WebNoticeCatalog.defaults, url: url) }
        #expect(try Data(contentsOf: url) == damaged)
        var source = WebNoticeSource()
        source.sites = []
        source.configurationIssue = WebNoticeConfiguration.loadIssue(url: url)
        #expect(await source.collect().warnings.contains { $0.contains("web-notices.json") })
        let empty = try JSONEncoder().encode(WebNoticeConfiguration(sites: []))
        try empty.write(to: url)
        #expect(WebNoticeConfiguration.load(url: url).isEmpty)
        #expect(try Data(contentsOf: url) == empty)
    }

    private func redMark(in image: CGImage) throws -> CGPoint {
        let context = try #require(CGContext(data: nil, width: image.width, height: image.height,
                                            bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                            space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        var xTotal = 0.0, yTotal = 0.0, count = 0.0
        for y in 0..<image.height {
            for x in 0..<image.width {
                let index = (y * image.width + x) * 4
                if bytes[index] > 160, bytes[index + 1] < 110, bytes[index + 2] < 110 {
                    xTotal += Double(x); yTotal += Double(y); count += 1
                }
            }
        }
        #expect(count > 100)
        return CGPoint(x: xTotal / max(1, count), y: yTotal / max(1, count))
    }
}

private final class LineCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.lock(); defer { lock.unlock() }; lines.append(line) }
    var values: [String] { lock.lock(); defer { lock.unlock() }; return lines }
}
#endif
