import Testing
import Foundation
import PDFKit
import CoreText
import ImageIO
@testable import SeoulLocalAgent

@Suite("논문 참고문헌 제외")
struct PrintReferencesTests {
    struct Line {
        let text: String
        var x: CGFloat = 50
        var y: CGFloat = 700
        var bold = false
    }
    private func pdf(_ pages: [[Line]]) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: "print-references-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "paper.pdf")
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        let context = try #require(CGContext(url as CFURL, mediaBox: &box, nil))
        for lines in pages {
            context.beginPDFPage(nil)
            for line in lines {
                context.textPosition = CGPoint(x: line.x, y: line.y)
                let text = NSAttributedString(string: line.text, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName((line.bold ? "Helvetica-Bold" : "Helvetica") as CFString, 12, nil)
                ])
                CTLineDraw(CTLineCreateWithAttributedString(text), context)
            }
            context.endPDFPage()
        }
        context.closePDF()
        return url
    }
    private func clean(_ url: URL) { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    private func ink(_ image: CGImage, rect: CGRect) throws -> Int {
        let data = try #require(image.dataProvider?.data)
        let bytes = CFDataGetBytePtr(data)!
        let channels = image.bitsPerPixel / 8
        var count = 0
        for y in Int(rect.minY)..<min(image.height, Int(rect.maxY)) {
            for x in Int(rect.minX)..<min(image.width, Int(rect.maxX)) {
                if bytes[y * image.bytesPerRow + x * channels] < 180 { count += 1 }
            }
        }
        return count
    }

    private var paperFront: [Line] {
        [.init(text: "A research paper", y: 780), .init(text: "Abstract", y: 740),
         .init(text: "We present a tested research method.", y: 710),
         .init(text: "1 Introduction", y: 660), .init(text: "Main body content.", y: 630)]
    }

    @Test("논문은 본문 혼합 쪽을 온전히 남기고 참고문헌·부록·후속 그림 쪽만 제거한다")
    func paperWholePages() throws {
        let source = try pdf([
            paperFront,
            [.init(text: "6 Conclusion", y: 740), .init(text: "Conclusion body must remain", y: 710),
             .init(text: "References", y: 640), .init(text: "[1] Author. Paper. 2024.", y: 610)],
            [.init(text: "[2] Author. Paper. 2023.")],
            [.init(text: "Extra information"), .init(text: "A Extended derivations", y: 650)],
            [.init(text: "Figure 3: Additional generated samples.", y: 80)], []
        ])
        defer { clean(source) }
        let plan = PrintReferences.detect(source)
        #expect(plan.paperDetected)
        #expect(plan.omittedPages == [2, 3, 4, 5])
        #expect(plan.masks.isEmpty)
        #expect(plan.preservedBoundaryPages == [2])
        #expect(plan.omissionReasons.count == 4)
        let composed = try PrintComposition.compose(source, options: PrintOptions())
        defer { if composed.isTemporary { try? FileManager.default.removeItem(at: composed.url) } }
        #expect(composed.contentPages == 2)
        let image = try #require(PrintPreviewRenderer.render(composed.url, sheet: 1, grayscale: true, maxPixel: 842))
        #expect(try ink(image, rect: CGRect(x: 45, y: 185, width: 350, height: 60)) > 50)
        var off = PrintOptions()
        off.excludeReferences = false
        #expect(try PrintComposition.compose(source, options: off).url == source)
        var range = PrintOptions()
        range.pageRange = "3-6"
        #expect(throws: (any Error).self) { try PrintComposition.compose(source, options: range) }
        range.pageRange = "2-6"
        range.numberUp = 4
        let subset = try PrintComposition.compose(source, options: range)
        defer { if subset.isTemporary { try? FileManager.default.removeItem(at: subset.url) } }
        #expect(subset.contentPages == 1)
        #expect(subset.sheets == 1)
    }

    @Test("참고문헌 앞 알파벳 부록·저자 정보는 제외하고 Future Work는 유지한다")
    func appendixBeforeReferences() throws {
        let source = try pdf([
            paperFront,
            [.init(text: "6 Conclusions"), .init(text: "7 Future Work", y: 650)],
            [.init(text: "Future work continues on this page.")],
            [.init(text: "A. Contributors and Acknowledgments"), .init(text: "A.1. Core Contributors", y: 650)],
            [.init(text: "B. Detailed Experiment Results"), .init(text: "Supplementary results", y: 650)],
            [.init(text: "References"), .init(text: "[1] Author. Paper. 2024.", y: 650)]
        ])
        defer { clean(source) }
        let plan = PrintReferences.detect(source)
        #expect(plan.paperDetected)
        #expect(plan.omittedPages == [3, 4, 5])
        #expect(plan.masks.isEmpty)
        #expect(plan.summary.contains("6쪽 → 3쪽"))
    }

    @Test("논문의 두 단 경계는 추출 순서와 무관하게 양쪽 내용을 모두 보존한다", arguments: [false, true])
    func paperColumns(reversed: Bool) throws {
        let body: [Line] = [.init(text: "LEFT COLUMN BODY", x: 50), .init(text: "More main text", x: 50, y: 650)]
        let refs: [Line] = [.init(text: "References", x: 325), .init(text: "[1] Author. Paper. 2024.", x: 325, y: 650)]
        let source = try pdf([paperFront, reversed ? refs + body : body + refs,
                              [.init(text: "[2] Author. Paper. 2023.")]])
        defer { clean(source) }
        let plan = PrintReferences.detect(source)
        #expect(plan.paperDetected)
        #expect(plan.omittedPages == [2])
        #expect(plan.masks.isEmpty)
        #expect(plan.preservedBoundaryPages == [2])
    }

    @Test("참고문헌 뒤 본문 재개·불명확한 글은 보존하고 이후 명시적 부록은 감지한다")
    func paperResumedAndUnknownBody() throws {
        for title in ["7 Methods", "V. Methods", "VII. Methods", "Methods", "Unlabelled content that needs review"] {
            let source = try pdf([paperFront,
                                  [.init(text: "References"), .init(text: "[1] Author. Paper. 2024.", y: 650)],
                                  [.init(text: title), .init(text: "This content must remain.", y: 650)],
                                  [.init(text: "Appendix A: Additional results"), .init(text: "Extra results.", y: 650)]])
            defer { clean(source) }
            let plan = PrintReferences.detect(source)
            #expect(plan.paperDetected)
            #expect(plan.omittedPages == [1, 3])
            #expect(plan.masks.isEmpty)
            if title.hasPrefix("Unlabelled") { #expect(plan.reviewPages == [3]) }
        }
    }

    @Test("후속 그림 쪽은 제외하고 낮게 시작하는 참고문헌 경계는 보존한다")
    func paperFigureBoundaries() throws {
        let source = try pdf([paperFront,
                              [.init(text: "References", y: 400), .init(text: "[1] Author. Paper. 2024.", y: 350)],
                              [.init(text: "Figure 2: Generated samples.", y: 80)], []])
        defer { clean(source) }
        let plan = PrintReferences.detect(source)
        #expect(plan.paperDetected)
        #expect(plan.omittedPages == [2, 3])
        #expect(plan.preservedBoundaryPages == [2])
    }

    @Test("본문의 Appendix 언급은 새 부록 시작으로 취급하지 않는다")
    func paperAppendixMention() throws {
        let source = try pdf([paperFront,
                              [.init(text: "Appendix B, we include further results there."), .init(text: "Main body.", y: 650)],
                              [.init(text: "References"), .init(text: "[1] Author. Paper. 2024.", y: 650)]])
        defer { clean(source) }
        #expect(PrintReferences.detect(source).omittedPages == [2])
    }

    @Test("결론 뒤 A로 시작하는 본문 문장은 알파벳 부록으로 오인하지 않는다")
    func paperSentenceBeginningWithA() throws {
        let source = try pdf([paperFront, [.init(text: "6 Conclusions")],
                              [.init(text: "A New research direction could improve the framework"),
                               .init(text: "This is still main body text.", y: 650)],
                              [.init(text: "References"), .init(text: "[1] Author. Paper. 2024.", y: 650)]])
        defer { clean(source) }
        let plan = PrintReferences.detect(source)
        #expect(plan.paperDetected)
        #expect(plan.omittedPages == [3])
    }

    @Test("초록 제목이 없어도 arXiv 식별·서론·검증된 인용 목록으로 논문을 감지한다")
    func paperWithoutAbstractHeading() throws {
        let front: [Line] = [.init(text: "An arbitrary paper title", y: 780),
                             .init(text: "arXiv:2601.12345v2 [cs.RO] 1 Jan 2026", y: 740),
                             .init(text: "1 Introduction", y: 650)]
        let source = try pdf([front, [.init(text: "References"), .init(text: "[1] Author. Paper. 2024.", y: 650)],
                              [.init(text: "A. Acknowledgments")]])
        defer { clean(source) }
        let plan = PrintReferences.detect(source)
        #expect(plan.paperDetected)
        #expect(plan.omittedPages == [1, 2])
    }

    @Test("참고문헌 뒤 그림 캡션이 있어도 불명확한 본문 문단은 보존한다")
    func paperProseWithCaption() throws {
        let source = try pdf([paperFront,
                              [.init(text: "References"), .init(text: "[1] Author. Paper. 2024.", y: 650)],
                              [.init(text: "This is an unlabelled paragraph whose role is uncertain and must remain."),
                               .init(text: "Figure 2: A related illustration.", y: 80)]])
        defer { clean(source) }
        let plan = PrintReferences.detect(source)
        #expect(plan.omittedPages == [1])
        #expect(plan.reviewPages == [3])
    }

    @Test("Background와 로마 숫자 서론을 쓰는 논문도 전체 쪽 제외를 적용한다",
          arguments: ["Background", "I. Introduction"])
    func alternativeIntroductions(title: String) throws {
        let front = paperFront.map { $0.text == "1 Introduction" ? Line(text: title, y: $0.y) : $0 }
        let source = try pdf([front, [.init(text: "References"), .init(text: "[1] Author. Paper. 2024.", y: 650)]])
        defer { clean(source) }
        let plan = PrintReferences.detect(source)
        #expect(plan.paperDetected)
        #expect(plan.omittedPages == [1])
        #expect(plan.masks.isEmpty)
    }

    @Test("초록·서론 없는 학술 에세이는 발행 유형과 DOI를 함께 요구하며 혼합 쪽을 보존한다")
    func journalWithoutSectionLabels() throws {
        for evidence in [["Essay", "DOI: 10.1234/journal.2024.001"], ["Essay"], ["DOI: 10.1234/journal.2024.001"]] {
            let front = evidence.enumerated().map { Line(text: $0.element, y: CGFloat(740 - $0.offset * 40)) }
            let source = try pdf([front,
                                  [.init(text: "Main discussion must remain", y: 740), .init(text: "References", y: 640),
                                   .init(text: "[1] Author. Paper. 2024.", y: 600)],
                                  [.init(text: "[2] Author. Paper. 2023.")]])
            defer { clean(source) }
            let plan = PrintReferences.detect(source)
            #expect(plan.paperDetected == (evidence.count == 2))
            if plan.paperDetected {
                #expect(plan.omittedPages == [2])
                #expect(plan.masks.isEmpty)
                #expect(plan.preservedBoundaryPages == [2])
            }
        }
    }

    @Test("분리된 캡션 글꼴·기호 라벨이 있는 후속 그림도 제외한다")
    func fragmentedFigureCaption() throws {
        let source = try pdf([paperFront,
                              [.init(text: "References"), .init(text: "[1] Author. Paper. 2024.", y: 650)],
                              [.init(text: ".", x: 50, y: 400), .init(text: "<EOS>", x: 325, y: 400),
                               .init(text: "Figure", x: 50, y: 100), .init(text: "2: Test", x: 90, y: 100),
                               .init(text: "plot", x: 132, y: 100),
                               .init(text: "This wrapped caption contains more than eight words and must belong to the figure.", y: 86)]])
        defer { clean(source) }
        let plan = PrintReferences.detect(source)
        #expect(plan.paperDetected)
        #expect(plan.omittedPages == [1, 2])
    }

    @Test("교대로 바뀌는 머리말은 본문 없는 참고문헌 쪽을 남기지 않는다")
    func alternatingHeaders() throws {
        let source = try pdf([
            [.init(text: "Even running title", y: 810)] + paperFront,
            [.init(text: "Odd running title", y: 810), .init(text: "More main body")],
            [.init(text: "Even running title", y: 810), .init(text: "More main body")],
            [.init(text: "Odd running title", y: 810), .init(text: "References", y: 740),
             .init(text: "[1] Author. Paper. 2024.", y: 700)]
        ])
        defer { clean(source) }
        let plan = PrintReferences.detect(source)
        #expect(plan.paperDetected)
        #expect(plan.omittedPages == [3])
    }

    @Test("다른 분야·출판 형식의 공개 논문 9개에서 본문 보존과 지원 한계를 검증한다",
          .enabled(if: ProcessInfo.processInfo.environment["SEOUL_PRINT_GENERAL_FIXTURE_DIR"] != nil),
          arguments: ["attention", "bert", "resnet", "dropout", "alphafold", "deseq2", "ligo", "moran", "ioannidis"])
    func generalPapers(name: String) throws {
        let fixtures = try #require(ProcessInfo.processInfo.environment["SEOUL_PRINT_GENERAL_FIXTURE_DIR"])
        let expected: [String: (paper: Bool, count: Int, kept: Int)] = [
            "attention": (true, 15, 10), "bert": (true, 16, 9), "resnet": (true, 12, 8),
            "dropout": (true, 30, 24), "deseq2": (true, 21, 20), "moran": (true, 12, 10),
            "ioannidis": (true, 6, 6),
            // These publisher PDFs have no bibliography heading. Keep them unchanged;
            // this is an explicit unsupported format, not a successful tail detection.
            "alphafold": (false, 12, 12), "ligo": (false, 16, 16)
        ]
        let expectation = try #require(expected[name])
        let source = URL(fileURLWithPath: fixtures).appending(path: name + ".pdf")
        let count = try #require(PDFDocument(url: source)?.pageCount)
        let plan = PrintReferences.detect(source)
        #expect(count == expectation.count)
        #expect(plan.paperDetected == expectation.paper)
        #expect(plan.omittedPages == Set(expectation.kept..<count))
        #expect(plan.masks.isEmpty)
        let filtered = try PrintComposition.compose(source, options: PrintOptions())
        defer { if filtered.isTemporary { try? FileManager.default.removeItem(at: filtered.url) } }
        #expect(filtered.contentPages == expectation.kept)
        #expect(PrintPreviewRenderer.pageCount(of: filtered.url) == expectation.kept)
        try verifyPreservedPixels(filtered: filtered.url, source: source, kept: expectation.kept, name: name)
        let qa = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appending(path: ".build/print-paper-generalization/results")
        try FileManager.default.createDirectory(at: qa, withIntermediateDirectories: true)
        try Data(contentsOf: filtered.url).write(to: qa.appending(path: name + "-filtered.pdf"), options: .atomic)
        let report: [String: Any] = ["key": name, "count": count, "kept": filtered.contentPages,
                                     "paperDetected": plan.paperDetected, "omitted": plan.omittedPages.sorted().map { $0 + 1 },
                                     "masks": plan.masks.keys.sorted().map { $0 + 1 }, "summary": plan.summary,
                                     "status": plan.paperDetected ? "detected" : "unsupported-no-bibliography-heading",
                                     "pixelComparedPages": expectation.kept]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: qa.appending(path: name + ".json"), options: .atomic)
        print("GENERAL_PAPER_QA \(name): \(plan.paperDetected ? "감지" : "미지원·원문 유지") · \(plan.summary) · \(expectation.kept)쪽 픽셀 일치")
    }

    private func verifyPreservedPixels(filtered: URL, source: URL, kept: Int, name: String) throws {
        var controlOptions = PrintOptions()
        controlOptions.excludeReferences = false
        controlOptions.pageRange = "1-\(kept)"
        let control = try PrintComposition.compose(source, options: controlOptions)
        defer { if control.isTemporary { try? FileManager.default.removeItem(at: control.url) } }
        for page in 0..<kept {
            let actual = try #require(PrintPreviewRenderer.render(filtered, sheet: page, grayscale: false, maxPixel: 640))
            let expected = try #require(PrintPreviewRenderer.render(control.url, sheet: page, grayscale: false, maxPixel: 640))
            #expect(actual.width == expected.width && actual.height == expected.height)
            #expect(actual.dataProvider?.data == expected.dataProvider?.data, "\(name), 원본 \(page + 1)쪽")
        }
    }

    @Test("다섯 실제 논문의 제외 범위와 보존 페이지의 출력 픽셀이 원문과 일치한다",
          .enabled(if: ProcessInfo.processInfo.environment["SEOUL_PRINT_PAPER_FIXTURE_DIR"] != nil),
          arguments: ["2606.23565v1", "2603.15546v1", "2503.14734v2", "2212.09748v2", "2006.11239v2"])
    func realPapers(name: String) throws {
        let fixtures = try #require(ProcessInfo.processInfo.environment["SEOUL_PRINT_PAPER_FIXTURE_DIR"])
        let kept = try #require(["2606.23565v1": 16, "2603.15546v1": 16, "2503.14734v2": 18,
                                "2212.09748v2": 9, "2006.11239v2": 9][name])
        let source = URL(fileURLWithPath: fixtures).appending(path: name + ".pdf")
        let original = try #require(PDFDocument(url: source))
        let plan = PrintReferences.detect(source)
        #expect(plan.paperDetected)
        #expect(plan.omittedPages == Set(kept..<original.pageCount))
        #expect(plan.masks.isEmpty)
        let filtered = try PrintComposition.compose(source, options: PrintOptions())
        defer { if filtered.isTemporary { try? FileManager.default.removeItem(at: filtered.url) } }
        #expect(filtered.contentPages == kept)
        #expect(PrintPreviewRenderer.pageCount(of: filtered.url) == kept)
        try verifyPreservedPixels(filtered: filtered.url, source: source, kept: kept, name: name)
        let qa = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appending(path: ".build/print-paper-qa")
        try FileManager.default.createDirectory(at: qa, withIntermediateDirectories: true)
        try Data(contentsOf: filtered.url).write(to: qa.appending(path: name + "-filtered.pdf"), options: .atomic)
        print("PAPER_QA \(name): \(plan.summary) · 보존 \(kept)쪽 전체 픽셀 비교 완료")
    }

    @Test("본문과 같은 쪽의 참고문헌만 제외하고 부록은 보존한다")
    func partialPageAndAppendix() throws {
        let source = try pdf([
            [.init(text: "Paper body on page one")],
            [.init(text: "Conclusion body must remain", y: 740),
             .init(text: "References", y: 640),
             .init(text: "[1] Author. Paper title. 2024.", y: 610)],
            [.init(text: "[2] Author. Another paper. 2023.")],
            [.init(text: "Appendix A: Additional results"), .init(text: "Appendix content must remain", y: 650)]
        ])
        defer { clean(source) }
        let plan = PrintReferences.detect(source)
        #expect(plan.omittedPages == [2])
        #expect(plan.masks[1]?.isEmpty == false)
        #expect(plan.masks[3] == nil)
        let composed = try PrintComposition.compose(source, options: PrintOptions())
        defer { if composed.isTemporary { try? FileManager.default.removeItem(at: composed.url) } }
        #expect(composed.sheets == 3)
        #expect(composed.appliedLocally)
        #expect(composed.referencesSummary.contains("부록 앞"))
        let image = try #require(PrintPreviewRenderer.render(composed.url, sheet: 1, grayscale: true, maxPixel: 842))
        // Raster coordinates grow downwards: verify actual printed ink, not text extraction.
        #expect(try ink(image, rect: CGRect(x: 45, y: 85, width: 300, height: 25)) > 50)
        #expect(try ink(image, rect: CGRect(x: 45, y: 185, width: 300, height: 55)) == 0)
        let appendix = try #require(PDFDocument(url: composed.url)?.page(at: 2)?.string)
        #expect(appendix.contains("Appendix content must remain"))
        let qa = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appending(path: ".build/print-qa")
        try FileManager.default.createDirectory(at: qa, withIntermediateDirectories: true)
        for (name, url) in [("before", source), ("after", composed.url)] {
            if let image = PrintPreviewRenderer.render(url, sheet: 1, grayscale: false, maxPixel: 1000),
               let destination = CGImageDestinationCreateWithURL(qa.appending(path: "references-\(name).png") as CFURL, "public.png" as CFString, 1, nil) {
                CGImageDestinationAddImage(destination, image, nil)
                #expect(CGImageDestinationFinalize(destination))
            }
        }
    }

    @Test("체크 해제는 원문을 유지하며 쪽 범위는 원본 번호를 따른다")
    func toggleAndOriginalPageNumbers() throws {
        let source = try pdf([
            [.init(text: "Original page one body")],
            [.init(text: "References"), .init(text: "[1] Author. Paper. 2024.", y: 650)],
            [.init(text: "[2] Author. Paper. 2023.")]
        ])
        defer { clean(source) }
        var options = PrintOptions()
        let filtered = try PrintComposition.compose(source, options: options)
        defer { if filtered.isTemporary { try? FileManager.default.removeItem(at: filtered.url) } }
        #expect(filtered.sheets == 1)
        options.excludeReferences = false
        let original = try PrintComposition.compose(source, options: options)
        #expect(original.url == source)
        #expect(original.sheets == 3)
        options.excludeReferences = true
        options.pageRange = "2-3"
        #expect(throws: (any Error).self) { try PrintComposition.compose(source, options: options) }
        options.pageRange = "1"
        let first = try PrintComposition.compose(source, options: options)
        defer { if first.isTemporary { try? FileManager.default.removeItem(at: first.url) } }
        #expect(first.sheets == 1)
    }

    @Test("제목 없는 문서·스캔본·본문의 References 언급을 변경하지 않는다")
    func conservativeDetection() throws {
        let fixtures: [[[Line]]] = [
            [[.init(text: "The references describe related work in 2024.")]],
            [[.init(text: "References")]],
            [[]]
        ]
        for pages in fixtures {
            let source = try pdf(pages)
            defer { clean(source) }
            #expect(!PrintReferences.detect(source).changed)
            let composed = try PrintComposition.compose(source, options: PrintOptions())
            #expect(composed.url == source)
            #expect(!composed.isTemporary)
        }
    }

    @Test("두 단 본문의 왼쪽을 보존하며 오른쪽 인용 목록만 가린다", arguments: [false, true])
    func twoColumnBoundary(reversedTextOrder: Bool) throws {
        let body: [Line] = [.init(text: "LEFT COLUMN BODY", x: 50, y: 700),
                            .init(text: "More left column content", x: 50, y: 650)]
        let references: [Line] = [.init(text: "References", x: 325, y: 700),
                                 .init(text: "[1] Author. Title. 2024.", x: 325, y: 650)]
        let source = try pdf([
            [.init(text: "Main paper body")],
            reversedTextOrder ? references + body : body + references
        ])
        defer { clean(source) }
        let result = try PrintComposition.compose(source, options: PrintOptions())
        defer { if result.isTemporary { try? FileManager.default.removeItem(at: result.url) } }
        #expect(result.sheets == 2)
        let image = try #require(PrintPreviewRenderer.render(result.url, sheet: 1, grayscale: true, maxPixel: 842))
        #expect(try ink(image, rect: CGRect(x: 45, y: 125, width: 250, height: 80)) > 100)
        #expect(try ink(image, rect: CGRect(x: 320, y: 125, width: 260, height: 80)) == 0)
    }

    @Test("반복 머리말만 있는 참고문헌 시작 쪽을 빈 종이로 남기지 않는다")
    func runningHeaderDoesNotKeepBlankPage() throws {
        let source = try pdf([
            [.init(text: "Running paper title", y: 790), .init(text: "Main paper body", y: 700)],
            [.init(text: "Running paper title", y: 790), .init(text: "References", y: 740),
             .init(text: "[1] Author. Title. 2024.", y: 700)]
        ])
        defer { clean(source) }
        #expect(PrintReferences.detect(source).omittedPages == [1])
        let result = try PrintComposition.compose(source, options: PrintOptions())
        defer { if result.isTemporary { try? FileManager.default.removeItem(at: result.url) } }
        #expect(result.sheets == 1)
    }

    @Test("비표준 부록 제목이나 인용 근거 없는 뒷부분을 삭제하지 않는다")
    func ambiguousContinuationIsPreserved() throws {
        let source = try pdf([
            [.init(text: "Paper body")],
            [.init(text: "References"), .init(text: "[1] Author. Paper. 2024.", y: 650)],
            [.init(text: "Additional experimental details"), .init(text: "This body must remain intact.", y: 650)]
        ])
        defer { clean(source) }
        let plan = PrintReferences.detect(source)
        #expect(plan.omittedPages == [1])
        #expect(plan.reviewPages == [3])
        #expect(plan.summary.contains("확인 필요"))
        let result = try PrintComposition.compose(source, options: PrintOptions())
        defer { if result.isTemporary { try? FileManager.default.removeItem(at: result.url) } }
        #expect(result.contentPages == 2)
    }

    @Test("같은 쪽에서 A 제목으로 시작하는 굵은 부록을 보존한다")
    func styledAppendixBoundary() throws {
        let source = try pdf([
            [.init(text: "Paper body")],
            [.init(text: "References", y: 740, bold: true),
             .init(text: "[1] Author. Title. 2024.", y: 700),
             .init(text: "A Additional Results", y: 600, bold: true),
             .init(text: "Appendix body remains visible", y: 560)]
        ])
        defer { clean(source) }
        let result = try PrintComposition.compose(source, options: PrintOptions())
        defer { if result.isTemporary { try? FileManager.default.removeItem(at: result.url) } }
        #expect(result.contentPages == 2)
        let image = try #require(PrintPreviewRenderer.render(result.url, sheet: 1, grayscale: true, maxPixel: 842))
        #expect(try ink(image, rect: CGRect(x: 45, y: 85, width: 350, height: 75)) == 0)
        #expect(try ink(image, rect: CGRect(x: 45, y: 225, width: 350, height: 75)) > 100)
    }

    @Test("여러 참고문헌 제목 표기를 감지한다", arguments: ["References", "REFERENCES AND NOTES", "Bibliography", "Works Cited", "7. References"])
    func headingVariants(_ title: String) throws {
        let source = try pdf([
            [.init(text: "Paper body")],
            [.init(text: title), .init(text: "[1] Author. Title. 2024.", y: 650)]
        ])
        defer { clean(source) }
        #expect(PrintReferences.detect(source).omittedPages == [1])
    }

    @Test("30쪽 확인은 참고문헌 제외·범위 적용 후 PDF 쪽수로 판정한다")
    @MainActor func largePrintThreshold() throws {
        var document = PrintModel.Document(source: URL(fileURLWithPath: "/tmp/paper.pdf"))
        document.pageCount = 45
        document.printOptions.numberUp = 4
        document.printOptions.sides = .twoSidedLongEdge
        document.composed = .init(url: document.source, sheets: 8, isTemporary: false, appliedLocally: true,
                                 referencesSummary: "참고문헌 제외 · 15쪽 생략", contentPages: 30)
        let prompt = try #require(PrintModel.largePrintMessage(for: [document]))
        #expect(prompt.contains("최종 30쪽"))
        #expect(prompt.contains("참고문헌 제외"))
        #expect(prompt.contains("paper.pdf"))
        document.composed?.contentPages = 29
        #expect(PrintModel.largePrintMessage(for: [document]) == nil)
        document.composed?.contentPages = 31
        document.printOptions.excludeReferences = false
        #expect(PrintModel.largePrintMessage(for: [document])?.contains("전체 내용 포함") == true)
    }

    @Test("기본 체크와 기존 설정 마이그레이션·저장·미리보기 무효화")
    func defaultsAndPersistence() throws {
        let legacy = Data(#"{"copies":2,"grayscale":true}"#.utf8)
        var options = try JSONDecoder().decode(PrintOptions.self, from: legacy)
        #expect(options.excludeReferences)
        #expect(options.copies == 2)
        #expect(options.grayscale)
        let signature = options.previewSignature
        options.excludeReferences = false
        #expect(signature != options.previewSignature)
        let restored = try JSONDecoder().decode(PrintOptions.self, from: JSONEncoder().encode(options))
        #expect(!restored.excludeReferences)
    }
}
