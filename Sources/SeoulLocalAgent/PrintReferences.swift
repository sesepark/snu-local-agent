import Foundation
import AppKit
import PDFKit
import CoreGraphics

/// Uses the PDF's text geometry. Original page numbers remain stable for page ranges.
/// No OCR guesses: scans without a text layer stay unchanged.
enum PrintReferences {
    struct Plan {
        var omittedPages = Set<Int>()
        var masks: [Int: [CGRect]] = [:]
        var summary = "참고문헌 제목을 찾지 못해 원문을 유지합니다"
        var reviewPages: [Int] = []
        var paperDetected = false
        var omissionReasons: [Int: String] = [:]
        var preservedBoundaryPages: [Int] = []
        var changed: Bool { !omittedPages.isEmpty || !masks.isEmpty }
    }

    static func detect(_ url: URL) -> Plan {
        let references = detectReferences(url)
        guard let pdf = PDFDocument(url: url),
              let paper = PrintPaperContent.detect(pdf, references: references) else { return references }
        return paper
    }

    /// The existing conservative path remains in use for non-paper documents.
    static func detectReferences(_ url: URL) -> Plan {
        guard let pdf = PDFDocument(url: url), pdf.pageCount > 0 else { return Plan() }
        let heading = try! NSRegularExpression(
            pattern: #"(?im)^[\t ]*(?:(?:\d+(?:\.\d+)*|[IVX]+)[.)]?[\t ]+)?(?:references(?: and notes| cited)?|(?:selected )?bibliography|literature cited|works cited|참고\s*문헌)[\t ]*[:：]?[\t ]*$"#)
        let appendix = try! NSRegularExpression(
            pattern: #"(?im)^[\t ]*(?:(?:[A-Z]|\d+)[.)]?[\t ]+)?(?:appendix|appendices|supplementary material|supplementary information|acknowledg(?:e)?ments|author contributions|contributors|funding|conflicts? of interest|부록)(?:[\t :：.]+[^\r\n]*)?$"#)
        let citation = try! NSRegularExpression(
            pattern: #"(?im)(?:^\s*\[\d+\]|^\s*\d+\.\s+\S|\b(?:19|20)\d{2}[a-z]?[.,;)]|\bdoi\b|arxiv|https?://)"#)
        // Skip the cover of longer documents, where a contents entry can resemble a heading.
        for index in (pdf.pageCount > 2 ? 1 : 0)..<pdf.pageCount {
            guard let page = pdf.page(at: index), let text = page.string else { continue }
            let ns = text as NSString
            for match in heading.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let after = NSRange(location: NSMaxRange(match.range), length: ns.length - NSMaxRange(match.range))
                var evidence = ns.substring(with: after)
                if index + 1 < pdf.pageCount { evidence += "\n" + (pdf.page(at: index + 1)?.string ?? "") }
                // Standalone heading plus bibliographic evidence, rather than a prose mention.
                let evidencePrefix = (evidence as NSString).substring(to: min((evidence as NSString).length, 1500))
                guard citation.firstMatch(in: evidencePrefix, range: NSRange(location: 0, length: (evidencePrefix as NSString).length)) != nil,
                      hasBibliographyEvidence(evidencePrefix) else { continue }
                var plan = Plan()
                var endPage = pdf.pageCount - 1
                var endOffset: Int?
                let headingStyle = style(page.selection(for: match.range))
                for next in index..<pdf.pageCount {
                    guard let value = pdf.page(at: next)?.string else { continue }
                    let start = next == index ? NSMaxRange(match.range) : 0
                    let length = (value as NSString).length
                    let explicit = appendix.firstMatch(in: value, range: NSRange(location: start, length: length - start))?.range.location
                    let styled = pdf.page(at: next).flatMap { sectionBoundary($0, text: value, after: start, headingSize: headingStyle.size) }
                    if let boundary = [explicit, styled].compactMap({ $0 }).min() {
                        endPage = next
                        endOffset = boundary
                        break
                    }
                }
                for current in index...endPage {
                    guard let sheet = pdf.page(at: current), let content = sheet.string else { continue }
                    let length = (content as NSString).length
                    let low = current == index ? match.range.location : 0
                    let high = current == endPage ? (endOffset ?? length) : length
                    guard high > low else { continue }
                    let sectionText = (content as NSString).substring(with: NSRange(location: low, length: high - low))
                    // Do not assume every page after the title is bibliography. Atypical
                    // continuations and unlabelled supplements stay printable for review.
                    if current > index && !hasBibliographyEvidence(sectionText) {
                        if current != endPage || endOffset == nil { plan.reviewPages.append(current + 1) }
                        break
                    }
                    let box = sheet.bounds(for: .cropBox)
                    let allLines = sheet.selection(for: NSRange(location: 0, length: length))?.selectionsByLine() ?? []
                    let headingBounds = current == index ? sheet.selection(for: match.range)?.bounds(for: sheet) : nil
                    let leftLines = allLines.filter { $0.bounds(for: sheet).maxX < box.midX + 8 && $0.bounds(for: sheet).width > 30 }
                    let rightLines = allLines.filter { $0.bounds(for: sheet).minX > box.midX - 8 && $0.bounds(for: sheet).width > 30 }
                    let twoColumns = leftLines.count >= 2 && rightLines.count >= 2
                    func inReferenceArea(_ line: PDFSelection) -> Bool {
                        guard let headingBounds else { return true }
                        let rect = line.bounds(for: sheet)
                        if twoColumns {
                            if headingBounds.minX > box.midX - 8 {
                                return rect.minX > box.midX - 8 && rect.minY < headingBounds.maxY + 2
                            }
                            return rect.minX > box.midX - 8 || rect.minY < headingBounds.maxY + 2
                        }
                        return rect.minY < headingBounds.maxY + 2
                    }
                    let before = (sheet.selection(for: NSRange(location: 0, length: low))?.selectionsByLine() ?? [])
                        + (current == index ? allLines.filter { !inReferenceArea($0) } : [])
                    let hasBodyBefore = before.contains { line in
                        let value = line.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        guard value.rangeOfCharacter(from: .letters) != nil else { return false }
                        let box = sheet.bounds(for: .cropBox)
                        let bounds = line.bounds(for: sheet)
                        // Running titles must not leave an otherwise empty references page.
                        if bounds.midY > box.maxY - 100 || bounds.midY < box.minY + 60 {
                            for neighbor in [current - 1, current + 1] where neighbor >= 0 && neighbor < pdf.pageCount {
                                guard let other = pdf.page(at: neighbor), let otherText = other.string else { continue }
                                let otherLines = other.selection(for: NSRange(location: 0, length: (otherText as NSString).length))?.selectionsByLine() ?? []
                                if otherLines.contains(where: {
                                    $0.string?.trimmingCharacters(in: .whitespacesAndNewlines) == value
                                        && abs($0.bounds(for: other).midY - bounds.midY) < 5
                                }) { return false }
                            }
                        }
                        return true
                    }
                    if !hasBodyBefore && !(current == endPage && endOffset != nil) {
                        plan.omittedPages.insert(current)
                    } else {
                        let lines = sheet.selection(for: NSRange(location: low, length: high - low))?.selectionsByLine() ?? []
                        let rects = lines.filter { inReferenceArea($0) }.map { $0.bounds(for: sheet).insetBy(dx: -1.5, dy: -1) }
                            .filter { !$0.isEmpty && !$0.isInfinite && !$0.isNull }
                        if !rects.isEmpty { plan.masks[current] = rects }
                    }
                }
                guard plan.changed else { continue }
                let ending = !plan.reviewPages.isEmpty ? "확인 가능한 인용 목록" : (endOffset == nil ? "끝" : "다음 절·부록 앞")
                plan.summary = "참고문헌 제외 · 원본 \(index + 1)쪽 제목부터 \(ending)까지 · \(plan.omittedPages.count)쪽 생략"
                if !plan.masks.isEmpty { plan.summary += " · 본문과 같은 쪽은 인용 목록만 가림" }
                if let uncertain = plan.reviewPages.first {
                    plan.summary += " · 확인 필요: \(uncertain)쪽 이후는 인용 목록 여부가 불명확해 보존"
                }
                return plan
            }
        }
        let hasText = (0..<pdf.pageCount).contains { !(pdf.page(at: $0)?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        var plan = Plan()
        if !hasText { plan.summary = "텍스트 없는 PDF · 참고문헌 자동 제외 불가 · 원문 유지" }
        return plan
    }

    private static func style(_ selection: PDFSelection?) -> (size: CGFloat, bold: Bool) {
        guard let text = selection?.attributedString, text.length > 0 else { return (0, false) }
        var size: CGFloat = 0
        var bold = false
        text.enumerateAttribute(.font, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            if let font = value as? NSFont {
                size = max(size, font.pointSize)
                bold = bold || font.fontDescriptor.symbolicTraits.contains(.bold)
            }
        }
        return (size, bold)
    }

    private static func sectionBoundary(_ page: PDFPage, text: String, after start: Int, headingSize: CGFloat) -> Int? {
        let pattern = #"(?m)^[\t ]*(?:[A-Z](?:\.\d+)*\.?|[1-9]\d*(?:\.\d+)*\.?)[\t ]+[A-Z][^\r\n]{2,90}$"#
        let regex = try! NSRegularExpression(pattern: pattern)
        let ns = text as NSString
        for match in regex.matches(in: text, range: NSRange(location: start, length: ns.length - start)) {
            let line = ns.substring(with: match.range)
            // Author initials and numbered bibliography entries can resemble section numbers.
            if line.range(of: #"\b(?:19|20)\d{2}\b|https?://|doi|arxiv"#, options: .regularExpression) != nil { continue }
            let value = style(page.selection(for: match.range))
            if headingSize > 0, value.size >= headingSize - 0.5, value.bold { return match.range.location }
        }
        return nil
    }

    static func hasBibliographyEvidence(_ text: String) -> Bool {
        func count(_ pattern: String) -> Int {
            (try? NSRegularExpression(pattern: pattern).numberOfMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length))) ?? 0
        }
        let entries = count(#"(?m)^\s*(?:\[\d+\]|\d+\.[\t ]+\S)"#)
        let years = count(#"\b(?:19|20)\d{2}[a-z]?[.,;)]"#)
        let venues = count(#"(?i)\b(?:proceedings|journal|conference|arxiv|preprint|doi|vol\.|pp\.|press|transactions)\b|https?://"#)
        let authors = count(#"(?m)^[\t ]*[A-Z][\p{L}’'-]+(?:,|[\t ]+[A-Z][\p{L}.]+)"#)
        return (entries > 0 && (years > 0 || venues > 0))
            || (years >= 2 && (venues >= 2 || authors >= 2))
    }

    /// Intersect with the complement of each rectangle; overlapping lines cannot cancel out.
    static func clip(_ rects: [CGRect], pageBox: CGRect, in context: CGContext) {
        for rect in rects {
            let hole = rect.intersection(pageBox)
            guard !hole.isNull, !hole.isEmpty else { continue }
            let regions = [
                CGRect(x: pageBox.minX, y: pageBox.minY, width: pageBox.width, height: hole.minY - pageBox.minY),
                CGRect(x: pageBox.minX, y: hole.maxY, width: pageBox.width, height: pageBox.maxY - hole.maxY),
                CGRect(x: pageBox.minX, y: hole.minY, width: hole.minX - pageBox.minX, height: hole.height),
                CGRect(x: hole.maxX, y: hole.minY, width: pageBox.maxX - hole.maxX, height: hole.height)
            ].filter { $0.width > 0 && $0.height > 0 }
            context.clip(to: regions)
        }
    }
}
