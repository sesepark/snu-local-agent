import Foundation
import CoreGraphics
import CoreText

/// Split the already imposed PDF, so odd/even means physical faces, not source pages.
enum ManualDuplex {
    static func calibration() throws -> URL {
        let destination = try PrintPreparation.directory().appending(path: "수동 양면 방향 시험-\(UUID()).pdf")
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let context = CGContext(destination as CFURL, mediaBox: &box, nil) else {
            throw AgentError.processFailed("시험 문서를 만들지 못했습니다.")
        }
        for page in 1...4 {
            context.beginPDFPage(nil)
            for (text, y, size) in [("TOP / FIRST EDGE  ^", 740.0, 28.0),
                                     ("PAGE \(page) / SHEET \((page + 1) / 2)", 550.0, 32.0),
                                     (page % 2 == 1 ? "FRONT" : "BACK", 480.0, 48.0),
                                     ("Pair 1 + 2, then 3 + 4. Both TOP marks must align.", 320.0, 16.0)] {
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: text,
                    attributes: [NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, size, nil)]))
                context.textPosition = CGPoint(x: 40, y: y)
                CTLineDraw(line, context)
            }
            context.endPDFPage()
        }
        context.closePDF()
        return destination
    }

    static func pages(count: Int, copies: Int, backs: Bool, reverse: Bool) -> [Int?] {
        guard count > 0 else { return [] }
        let faces: [Int?] = stride(from: backs ? 1 : 0, to: count + (backs && count % 2 == 1 ? 1 : 0), by: 2)
            .map { $0 < count ? $0 : nil }
        let result = Array(repeating: faces, count: max(1, copies)).flatMap { $0 }
        return reverse ? Array(result.reversed()) : result
    }

    static func compose(_ source: URL, copies: Int, backs: Bool, reverse: Bool, rotate: Bool) throws -> URL {
        guard let document = CGPDFDocument(source as CFURL), document.numberOfPages > 0,
              let first = document.page(at: 1) else {
            throw AgentError.processFailed("수동 양면 PDF를 열지 못했습니다.")
        }
        let destination = try PrintPreparation.directory().appending(path: "duplex-\(UUID()).pdf")
        var box = first.getBoxRect(.cropBox)
        if Int(first.rotationAngle) % 180 != 0 {
            box = CGRect(x: 0, y: 0, width: box.height, height: box.width)
        } else { box.origin = .zero }
        guard let context = CGContext(destination as CFURL, mediaBox: &box, nil) else {
            throw AgentError.processFailed("수동 양면 PDF를 만들지 못했습니다.")
        }
        for index in pages(count: document.numberOfPages, copies: copies, backs: backs, reverse: reverse) {
            context.beginPDFPage(nil)
            if let index, let page = document.page(at: index + 1) {
                context.saveGState()
                context.concatenate(PrintComposition.transform(for: page, into: box, rotation: rotate ? 180 : 0))
                context.drawPDFPage(page)
                context.restoreGState()
            }
            context.endPDFPage()
        }
        context.closePDF()
        return destination
    }
}
