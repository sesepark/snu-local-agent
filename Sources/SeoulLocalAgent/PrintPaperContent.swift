import AppKit
import PDFKit

/// Whole-page paper filtering. A mixed page is kept intact; masks are never produced.
enum PrintPaperContent {
    private enum Role {
        case body, references, appendix, notice, uncertain

        var reason: String? {
            switch self {
            case .references: "참고문헌·후속 그림"
            case .appendix: "부록·보충자료"
            case .notice: "감사·저자 정보·고지"
            default: nil
            }
        }
    }

    private struct Line {
        let text: String
        let bounds: CGRect
        let size: CGFloat
        let bold: Bool
    }

    private struct Page {
        let box: CGRect
        let lines: [Line]
    }

    private static let referencesTitle = #"(?i)^(?:(?:\d+(?:\.\d+)*|[IVX]+)[.)]?\s+)?(?:references(?: and notes| cited)?|(?:selected )?bibliography|literature cited|works cited|참고\s*문헌)\s*[:：]?$"#
    private static let appendixTitle = #"(?i)^(?:(?:[A-Z]|\d+)[.)]?\s+)?(?:(?:appendix|appendices|부록)(?:\s+[A-Z0-9])?|supplementary material|supplementary information|supplemental material|supporting information|extra information|extended data)(?:\s*[:：.]\s+[^\r\n]+)?\s*$"#
    private static let noticeTitle = #"(?i)^(?:(?:[A-Z]|\d+)[.)]?\s+)?(?:acknowledg(?:e)?ments(?: and disclosure of funding)?|contributors(?: and acknowledg(?:e)?ments)?|author contributions|author biographies|funding|conflicts? of interest|competing interests|감사의 글|저자 기여|이해상충)\s*[:：]?$"#
    private static let letteredTitle = #"^[A-Z](?:\.\d+)*\.?\s+[A-Z][^\r\n]{2,90}$"#
    private static let mainTitle = #"(?i)^(?:(?:\d+(?:\.\d+)*|[IVX]+)[.)]?\s+)?(?:introduction|background|related work|methods?|methodology|materials and methods|results(?: and discussion)?|discussion|conclusions?|future work|limitations|broader impact|experimental setup|experiments?|evaluation|서론|결론)\s*[:：]?$"#
    private static let endingTitle = #"(?i)^(?:(?:\d+|[IVX]+)[.)]?\s+)?(?:conclusions?|future work|결론)\s*[:：]?$"#

    static func detect(_ pdf: PDFDocument, references: PrintReferences.Plan) -> PrintReferences.Plan? {
        // A references mention alone cannot opt an arbitrary PDF into aggressive filtering.
        let front = (0..<min(3, pdf.pageCount)).compactMap { pdf.page(at: $0)?.string }.joined(separator: "\n")
        let firstPage = pdf.page(at: 0)?.string ?? ""
        let academicHeader = matches(#"(?im)^\s*(?:abstract|초록|요약)(?:[\t :：.—-]|$)"#, front)
            || matches(#"(?im)^\s*arxiv:\d{4}\.\d{4,5}(?:v\d+)?\s*\[[^\]\r\n]+\]"#, firstPage)
        let introduction = matches(#"(?im)^\s*(?:(?:1|I)[.)]?\s+)?(?:introduction|background|서론)\s*$"#, front)
        // Some journal articles/essays have neither an Abstract label nor Introduction.
        // Require both an explicit publication type and a DOI, as well as the validated
        // bibliography below, before applying the whole-page policy to those documents.
        let journalArticle = matches(#"(?im)^\s*(?:research article|article|essay)\s*$"#, firstPage)
            && matches(#"(?i)(?:doi\s*:\s*|doi\.org/)10\.\d{4,9}/\S+"#, firstPage)
        guard (academicHeader && introduction) || journalArticle,
              !matches(#"(?im)^\s*(?:table of contents|contents|목차)\s*$"#, front),
              let firstReference = references.omittedPages.union(Set(references.masks.keys)).min() else { return nil }

        let raw = (0..<pdf.pageCount).map { index -> Page in
            guard let page = pdf.page(at: index) else { return Page(box: .zero, lines: []) }
            let text = page.string ?? ""
            let selections = page.selection(for: NSRange(location: 0, length: (text as NSString).length))?.selectionsByLine() ?? []
            return Page(box: page.bounds(for: .cropBox), lines: selections.compactMap { selection in
                let text = selection.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let bounds = selection.bounds(for: page)
                guard !text.isEmpty, !bounds.isEmpty, !bounds.isInfinite, !bounds.isNull else { return nil }
                var size: CGFloat = 0
                var bold = false
                if let attributed = selection.attributedString {
                    attributed.enumerateAttribute(.font, in: NSRange(location: 0, length: attributed.length)) { value, _, _ in
                        if let font = value as? NSFont {
                            size = max(size, font.pointSize)
                            bold = bold || font.fontDescriptor.symbolicTraits.contains(.bold)
                        }
                    }
                }
                return Line(text: text, bounds: bounds, size: size, bold: bold)
            })
        }
        let pages = raw.enumerated().map { index, page in
            Page(box: page.box, lines: readingOrder(page.lines.filter { line in
                if matches(#"^\d+$"#, line.text), line.bounds.midY < page.box.minY + 60 { return false }
                guard line.bounds.midY > page.box.maxY - 100 || line.bounds.midY < page.box.minY + 60 else { return true }
                // Ignore running titles only when neighboring pages corroborate both text and position.
                return ![index - 2, index - 1, index + 1, index + 2].filter { raw.indices.contains($0) }.contains { other in
                    raw[other].lines.contains { $0.text == line.text && abs($0.bounds.midY - line.bounds.midY) < 5 }
                }
            }, box: page.box))
        }
        guard let referenceLine = pages[firstReference].lines.first(where: { matches(referencesTitle, $0.text) }) else { return nil }
        let headingSize = referenceLine.size
        let bodySizes = raw.prefix(3).flatMap(\.lines).filter { $0.text.count > 45 && $0.size > 0 }.map(\.size).sorted()
        let bodySize = bodySizes.isEmpty ? headingSize : bodySizes[bodySizes.count / 2]
        func letteredHeading(_ line: Line) -> Bool {
            guard matches(letteredTitle, line.text), !matches(#"[,;.!?。]$"#, line.text),
                  !PrintReferences.hasBibliographyEvidence(line.text) else { return false }
            // Bare "A ..." also begins ordinary sentences. Require typography unless the
            // letter has a section-number dot; do not require an embedded font's bold trait.
            return matches(#"^[A-Z]\."#, line.text) || line.bold || line.size >= bodySize * 1.08
        }
        var role = Role.body
        var sawEnding = false
        var plan = PrintReferences.Plan()
        plan.paperDetected = true

        for (index, page) in pages.enumerated() {
            var hasBody = false
            var hasUncertainty = false
            var reasons = Set<String>()
            let eligible = index >= firstReference || sawEnding
            let hasOptionalHeading = page.lines.contains { line in
                heading(line, relativeTo: headingSize)
                    && (matches(appendixTitle, line.text) || (eligible && (matches(noticeTitle, line.text) || letteredHeading(line))))
            }
            let bibliography = PrintReferences.hasBibliographyEvidence(page.lines.map(\.text).joined(separator: "\n"))
            if role == .references, !bibliography, !hasOptionalHeading, !figurePage(page.lines) {
                role = .uncertain
            }

            for line in page.lines {
                let isHeading = heading(line, relativeTo: headingSize)
                var next: Role?
                if isHeading, matches(referencesTitle, line.text), index >= firstReference {
                    next = .references
                } else if isHeading, matches(appendixTitle, line.text), index > 0 {
                    next = .appendix
                } else if isHeading, matches(noticeTitle, line.text), index >= firstReference || sawEnding {
                    next = .notice
                } else if isHeading, matches(mainTitle, line.text) {
                    // I/V/X can be Roman section numbers as well as appendix letters.
                    // Preserve a recognized main section when that interpretation is ambiguous.
                    next = .body
                } else if isHeading, letteredHeading(line), index >= firstReference || sawEnding {
                    // Lettered appendices need no literal "Appendix" or bold font trait.
                    next = .appendix
                }
                if let next {
                    // A low first heading can have a textless illustration above it. Keep that
                    // boundary page even if PDFKit exposes no text from the illustration.
                    if role == .body, next != .body, line.bounds.maxY < page.box.minY + page.box.height * 0.75 {
                        hasBody = true
                    }
                    role = next
                }
                if isHeading, matches(endingTitle, line.text) { sawEnding = true }
                if role == .body { hasBody = true }
                if role == .uncertain { hasUncertainty = true }
                if let reason = role.reason { reasons.insert(reason) }
            }

            // Textless pages inherit the current section, including post-reference images.
            if page.lines.isEmpty {
                hasBody = role == .body
                hasUncertainty = role == .uncertain
                if let reason = role.reason { reasons.insert(reason) }
            }
            if !hasBody, !hasUncertainty, !reasons.isEmpty {
                plan.omittedPages.insert(index)
                plan.omissionReasons[index] = reasons.sorted().joined(separator: "·")
            } else if hasBody, !reasons.isEmpty {
                plan.preservedBoundaryPages.append(index + 1)
            }
            if hasUncertainty { plan.reviewPages.append(index + 1) }
        }
        // A section-title false positive must never turn an entire document into empty output.
        guard plan.omittedPages.count < pdf.pageCount else { return nil }
        plan.summary = "논문 뒷부분 제외 · \(pdf.pageCount)쪽 → \(pdf.pageCount - plan.omittedPages.count)쪽"
        if !plan.omittedPages.isEmpty { plan.summary += " · 원본 \(pageRanges(plan.omittedPages.map { $0 + 1 }))쪽 생략" }
        if !plan.preservedBoundaryPages.isEmpty {
            plan.summary += " · 본문 혼합 \(pageRanges(plan.preservedBoundaryPages))쪽은 전체 유지"
        }
        if !plan.reviewPages.isEmpty { plan.summary += " · 확인 필요: \(pageRanges(plan.reviewPages))쪽은 불명확해 유지" }
        return plan
    }

    private static func matches(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func heading(_ line: Line, relativeTo referenceSize: CGFloat) -> Bool {
        // PDFKit may report Helvetica without a bold trait for embedded heading fonts.
        line.text.count <= 110 && line.size > 0 && line.size >= referenceSize * 0.9
    }

    private static func figurePage(_ lines: [Line]) -> Bool {
        if lines.isEmpty { return true }
        // PDFKit sometimes separates "Figure" and "4: ..." on the same baseline.
        // Rejoin only caption fragments here; the body's reading order is unaffected.
        var fragments = lines
        var captionsJoined: [Line] = []
        while !fragments.isEmpty {
            let line = fragments.removeFirst()
            if matches(#"(?i)^(?:figure|fig\.?|table)$"#, line.text),
               let index = fragments.firstIndex(where: {
                   abs($0.bounds.midY - line.bounds.midY) < 2
                       && $0.bounds.minX >= line.bounds.maxX - 1
                       && $0.bounds.minX - line.bounds.maxX <= line.size * 2
                       && matches(#"^[A-Z]?\d+[.:\s]"#, $0.text)
               }) {
                let rest = fragments.remove(at: index)
                captionsJoined.append(Line(text: line.text + " " + rest.text, bounds: line.bounds.union(rest.bounds),
                                           size: max(line.size, rest.size), bold: line.bold || rest.bold))
            } else { captionsJoined.append(line) }
        }
        let lines = captionsJoined.sorted { $0.bounds.midY > $1.bounds.midY }
        // Captions may wrap, but prose elsewhere on the page must not become a figure label.
        let text = lines.map(\.text).joined(separator: " ")
        let captions = lines.indices.filter { matches(#"(?i)^(?:figure|fig\.?|table)\s+[A-Z]?\d+[.:\s]"#, lines[$0].text) }
        guard !captions.isEmpty, text.split(whereSeparator: \.isWhitespace).count <= 180 else { return false }
        var captionLines = Set(captions)
        for start in captions {
            let caption = lines[start]
            var baseline = caption.bounds.midY
            while true {
                // Italic/bold words can split a single caption row into several selections.
                let row = lines.indices.filter {
                    abs(lines[$0].bounds.midY - baseline) < 2 && abs(lines[$0].size - caption.size) < 1
                        && lines[$0].bounds.minX >= caption.bounds.minX - 12
                }.sorted { lines[$0].bounds.minX < lines[$1].bounds.minX }
                var right = caption.bounds.minX
                for index in row {
                    guard lines[index].bounds.minX <= right + caption.size * 2 else { break }
                    captionLines.insert(index)
                    right = max(right, lines[index].bounds.maxX)
                }
                guard let next = lines.first(where: {
                    let gap = baseline - $0.bounds.midY
                    return gap > 2 && gap <= caption.size * 1.8
                        && abs($0.bounds.minX - caption.bounds.minX) < 12 && abs($0.size - caption.size) < 1
                }) else { break }
                baseline = next.bounds.midY
            }
        }
        return lines.indices.allSatisfy { index in
            captionLines.contains(index)
                || matches(#"^[\p{P}\p{S}]+$"#, lines[index].text)
                || (lines[index].text.split(whereSeparator: \.isWhitespace).count <= 8
                    && !matches(#"[.!?。]$"#, lines[index].text))
        }
    }

    private static func readingOrder(_ lines: [Line], box: CGRect) -> [Line] {
        let left = lines.filter { $0.bounds.maxX < box.midX + 8 && $0.bounds.width > 30 }
        let right = lines.filter { $0.bounds.minX > box.midX - 8 && $0.bounds.width > 30 }
        let vertical = lines.sorted { $0.bounds.midY > $1.bounds.midY }
        guard left.count >= 2, right.count >= 2 else { return vertical }
        // Full-width captions/headings separate bands; each band's left column precedes its right.
        var result: [Line] = []
        var band: [Line] = []
        func flush() {
            result += band.filter { $0.bounds.minX < box.midX - 8 }
            result += band.filter { $0.bounds.minX >= box.midX - 8 }
            band.removeAll(keepingCapacity: true)
        }
        for line in vertical {
            if line.bounds.minX < box.midX - 8, line.bounds.maxX > box.midX + 8 {
                flush()
                result.append(line)
            } else { band.append(line) }
        }
        flush()
        return result
    }

    static func pageRanges(_ pages: [Int]) -> String {
        let sorted = Set(pages).sorted()
        var ranges: [String] = []
        var index = 0
        while index < sorted.count {
            let start = sorted[index]
            var end = start
            while index + 1 < sorted.count, sorted[index + 1] == end + 1 { index += 1; end = sorted[index] }
            ranges.append(start == end ? "\(start)" : "\(start)–\(end)")
            index += 1
        }
        return ranges.joined(separator: ", ")
    }
}
