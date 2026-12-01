import Foundation
import PDFKit

enum OfficePDFExport {
    /// Pin export settings rather than relying on LibreOffice's defaults. Keep
    /// diagram images at their original resolution and embed standard PDF fonts.
    static func filter(for source: URL) -> String {
        let name: String
        switch source.pathExtension.lowercased() {
        case "ppt", "pptx", "odp": name = "impress_pdf_Export"
        case "xls", "xlsx", "ods": name = "calc_pdf_Export"
        default: name = "writer_pdf_Export"
        }
        return "pdf:\(name):" + #"{"UseLosslessCompression":{"type":"boolean","value":"true"},"ReduceImageResolution":{"type":"boolean","value":"false"},"EmbedStandardFonts":{"type":"boolean","value":"true"},"ExportNotesPages":{"type":"boolean","value":"false"},"ExportOnlyNotesPages":{"type":"boolean","value":"false"},"ExportHiddenSlides":{"type":"boolean","value":"false"}}"#
    }

    /// Only substitutes unavailable families; real Office fonts remain first.
    /// Include both Korean and English Windows names. In particular, don't let
    /// a missing Korean family resolve to an arbitrary Latin font.
    static let koreanFontAliases: String = [
        ("맑은 고딕", ["Malgun Gothic", "Apple SD Gothic Neo", "NanumGothic"]),
        ("Malgun Gothic", ["맑은 고딕", "Apple SD Gothic Neo", "NanumGothic"]),
        ("굴림", ["Gulim", "Apple SD Gothic Neo", "NanumGothic"]),
        ("Gulim", ["굴림", "Apple SD Gothic Neo", "NanumGothic"]),
        ("돋움", ["Dotum", "Apple SD Gothic Neo", "NanumGothic"]),
        ("Dotum", ["돋움", "Apple SD Gothic Neo", "NanumGothic"]),
        ("바탕", ["Batang", "AppleMyungjo", "NanumMyeongjo"]),
        ("Batang", ["바탕", "AppleMyungjo", "NanumMyeongjo"]),
    ].map { family, alternatives in
        "<alias><family>\(family)</family><accept>"
            + alternatives.map { "<family>\($0)</family>" }.joined()
            + "</accept></alias>"
    }.joined(separator: "\n")
}

/// Check the presentation's actual slide list, not the number of slide XML
/// files (which can include unreferenced parts). Hidden slides follow the export
/// policy above. Reading relationships also handles renamed/reordered parts.
struct OfficePresentationGeometry {
    let visibleSlides: Int
    let size: CGSize

    static func read(_ source: URL) throws -> Self? {
        guard source.pathExtension.lowercased() == "pptx" else { return nil }
        let archive = try ZipArchive(Data(contentsOf: source, options: .mappedIfSafe))
        let presentation = try OfficeXML(archive.read("ppt/presentation.xml"))
        let relationships = try OfficeXML(archive.read("ppt/_rels/presentation.xml.rels"))
        guard let dimensions = presentation.elements.first(where: { $0.name == "sldSz" }),
              let width = Double(dimensions.attributes["cx"] ?? ""),
              let height = Double(dimensions.attributes["cy"] ?? ""),
              width.isFinite, height.isFinite, width > 0, height > 0 else {
            throw AgentError.processFailed("PPTX 슬라이드 크기를 읽지 못했습니다.")
        }
        var visible = 0
        for slide in presentation.elements where slide.name == "sldId" {
            guard let id = slide.attributes.first(where: { $0.key.hasSuffix(":id") })?.value,
                  let relationship = relationships.elements.first(where: {
                      $0.name == "Relationship" && $0.attributes["Id"] == id
                  }), relationship.attributes["TargetMode"] != "External",
                  let target = relationship.attributes["Target"],
                  let resolved = URL(string: target, relativeTo: URL(string: "file:///ppt/presentation.xml")!)?.absoluteURL,
                  resolved.scheme == "file", resolved.path.hasPrefix("/ppt/") else {
                throw AgentError.processFailed("PPTX 슬라이드 연결을 읽지 못했습니다.")
            }
            let part = try OfficeXML(archive.read(String(resolved.path.dropFirst())))
            guard let root = part.elements.first, root.name == "sld" else {
                throw AgentError.processFailed("PPTX 슬라이드를 읽지 못했습니다.")
            }
            if !["0", "false", "off"].contains(root.attributes["show"] ?? "true") { visible += 1 }
        }
        guard visible > 0 else {
            throw AgentError.processFailed("PPTX에 내보낼 슬라이드가 없습니다. 숨김 설정을 확인해 주세요.")
        }
        // OOXML uses 914400 EMU per inch; PDF uses 72 points per inch.
        return Self(visibleSlides: visible, size: CGSize(width: width / 12700, height: height / 12700))
    }

    func validate(_ pdf: PDFDocument) throws {
        guard pdf.pageCount == visibleSlides else {
            throw AgentError.processFailed("PPTX 슬라이드는 \(visibleSlides)장인데 PDF는 \(pdf.pageCount)쪽입니다. 누락된 결과는 저장하지 않았습니다.")
        }
        for index in 0 ..< pdf.pageCount {
            guard let page = pdf.page(at: index) else {
                throw AgentError.processFailed("PDF \(index + 1)쪽을 읽지 못했습니다.")
            }
            let bounds = page.bounds(for: .mediaBox)
            guard bounds.width.isFinite, bounds.height.isFinite,
                  abs(bounds.width - size.width) < 1, abs(bounds.height - size.height) < 1,
                  page.rotation % 360 == 0 else {
                throw AgentError.processFailed("PDF \(index + 1)쪽의 크기가 원본 슬라이드와 다릅니다. 잘못된 결과는 저장하지 않았습니다.")
            }
        }
    }
}

private final class OfficeXML: NSObject, XMLParserDelegate {
    struct Element {
        let name: String
        let attributes: [String: String]
    }
    var elements: [Element] = []

    init(_ data: Data) throws {
        super.init()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = self
        guard parser.parse() else {
            throw AgentError.processFailed("PPTX 내부 XML을 읽지 못했습니다.")
        }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String]) {
        let local = String(elementName.split(separator: ":").last ?? Substring(elementName))
        // Retain only structural metadata, never all text/image nodes of a deck.
        let presentation = namespaceURI == "http://schemas.openxmlformats.org/presentationml/2006/main"
            || namespaceURI == "http://purl.oclc.org/ooxml/presentationml/main"
        let relationship = namespaceURI == "http://schemas.openxmlformats.org/package/2006/relationships"
        if (presentation && ["sldSz", "sldId", "sld"].contains(local))
            || (relationship && local == "Relationship") {
            elements.append(Element(name: local, attributes: attributes))
        }
    }
}
