import AppKit
import Foundation
import PDFKit
import Testing
@testable import SeoulLocalAgent

@Suite("Office PDF fidelity")
struct OfficePDFExportTests {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "Office 한글 #100%-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Small real OOXML package: Korean text, a diagram, a table, a hidden
    /// slide, and a dangling slide part. Relationship order differs from names.
    private func fixture(in directory: URL) throws -> URL {
        let staging = directory.appending(path: "package")
        let p = "http://schemas.openxmlformats.org/presentationml/2006/main"
        let a = "http://schemas.openxmlformats.org/drawingml/2006/main"
        let r = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
        let rel = "http://schemas.openxmlformats.org/package/2006/relationships"
        let width = 12192000, height = 6858000
        var parts: [String: String] = [
            "[Content_Types].xml": """
            <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
            <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
            <Default Extension="xml" ContentType="application/xml"/>
            <Override PartName="/ppt/presentation.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml"/>
            \((1...4).map { "<Override PartName=\"/ppt/slides/slide\($0).xml\" ContentType=\"application/vnd.openxmlformats-officedocument.presentationml.slide+xml\"/>" }.joined())
            </Types>
            """,
            "_rels/.rels": "<Relationships xmlns=\"\(rel)\"><Relationship Id=\"rId1\" Type=\"\(r)/officeDocument\" Target=\"ppt/presentation.xml\"/></Relationships>",
            "ppt/presentation.xml": """
            <p:presentation xmlns:p="\(p)" xmlns:links="\(r)"><p:sldIdLst>
            <p:sldId id="256" links:id="second"/><p:sldId id="257" links:id="first"/><p:sldId id="258" links:id="hidden"/>
            </p:sldIdLst><p:sldSz cx="\(width)" cy="\(height)"/><p:notesSz cx="6858000" cy="9144000"/>
            <p:extLst><p:ext uri="test"><p14:sldIdLst xmlns:p14="http://schemas.microsoft.com/office/powerpoint/2010/main"><p14:sldId id="256"/></p14:sldIdLst></p:ext></p:extLst></p:presentation>
            """,
            "ppt/_rels/presentation.xml.rels": """
            <Relationships xmlns="\(rel)">
            <Relationship Id="first" Type="\(r)/slide" Target="slides/slide1.xml"/>
            <Relationship Id="second" Type="\(r)/slide" Target="slides/slide2.xml"/>
            <Relationship Id="hidden" Type="\(r)/slide" Target="slides/slide3.xml"/>
            </Relationships>
            """,
        ]
        for index in 1...4 {
            let title = index == 2 ? "한글 발표자료 변환 확인" : "도표와 표 배치 확인"
            let shape = """
            <p:sp><p:nvSpPr><p:cNvPr id="2" name="제목"/><p:cNvSpPr txBox="1"/><p:nvPr/></p:nvSpPr>
            <p:spPr><a:xfrm><a:off x="600000" y="500000"/><a:ext cx="10800000" cy="900000"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom><a:noFill/></p:spPr>
            <p:txBody><a:bodyPr/><a:lstStyle/><a:p><a:r><a:rPr lang="ko-KR" sz="3200"><a:solidFill><a:srgbClr val="14253D"/></a:solidFill><a:latin typeface="Malgun Gothic"/><a:ea typeface="맑은 고딕"/></a:rPr><a:t>\(title)</a:t></a:r></a:p></p:txBody></p:sp>
            """
            let diagram = """
            <p:sp><p:nvSpPr><p:cNvPr id="3" name="흐름도"/><p:cNvSpPr/><p:nvPr/></p:nvSpPr>
            <p:spPr><a:xfrm><a:off x="600000" y="2100000"/><a:ext cx="4500000" cy="1200000"/></a:xfrm><a:prstGeom prst="rightArrow"><a:avLst/></a:prstGeom><a:solidFill><a:srgbClr val="2860A4"/></a:solidFill></p:spPr></p:sp>
            """
            let cell = "<a:tc><a:txBody><a:bodyPr/><a:lstStyle/><a:p><a:r><a:rPr lang=\"ko-KR\" sz=\"2200\"><a:ea typeface=\"맑은 고딕\"/></a:rPr><a:t>검증 결과 정상</a:t></a:r></a:p></a:txBody><a:tcPr/></a:tc>"
            let table = """
            <p:graphicFrame><p:nvGraphicFramePr><p:cNvPr id="4" name="표"/><p:cNvGraphicFramePr/><p:nvPr/></p:nvGraphicFramePr>
            <p:xfrm><a:off x="600000" y="4000000"/><a:ext cx="10000000" cy="1400000"/></p:xfrm>
            <a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/table"><a:tbl><a:tblPr/><a:tblGrid><a:gridCol w="5000000"/><a:gridCol w="5000000"/></a:tblGrid><a:tr h="700000">\(cell)\(cell)</a:tr><a:tr h="700000">\(cell)\(cell)</a:tr></a:tbl></a:graphicData></a:graphic></p:graphicFrame>
            """
            parts["ppt/slides/slide\(index).xml"] = """
            <p:sld xmlns:p="\(p)" xmlns:a="\(a)" show="\(index == 3 ? "0" : "1")"><p:cSld><p:spTree>
            <p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr/>
            \(shape)\(diagram)\(table)</p:spTree></p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:sld>
            """
        }
        for (name, xml) in parts {
            let url = staging.appending(path: name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try xml.write(to: url, atomically: true, encoding: .utf8)
        }
        let source = directory.appending(path: "발표 #100%.pptx")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.arguments = ["-q", "-r", source.path, "."]
        process.currentDirectoryURL = staging
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return source
    }

    @Test("Slide list excludes hidden and unreferenced parts, and accepts other XML prefixes")
    func sourceGeometry() throws {
        let work = try directory()
        defer { try? FileManager.default.removeItem(at: work) }
        let source = try fixture(in: work)
        let geometry = try #require(try OfficePresentationGeometry.read(source))
        #expect(geometry.visibleSlides == 2)
        #expect(geometry.size == CGSize(width: 960, height: 540))
    }

    @Test("Missing slides, wrong page sizes, and rotations are rejected")
    func rejectDamagedResult() throws {
        let expected = OfficePresentationGeometry(visibleSlides: 2, size: CGSize(width: 960, height: 540))
        let pdf = PDFDocument()
        #expect(throws: (any Error).self) { try expected.validate(pdf) }
        for _ in 0..<2 {
            let page = PDFPage()
            page.setBounds(CGRect(x: 0, y: 0, width: 960, height: 540), for: .mediaBox)
            pdf.insert(page, at: pdf.pageCount)
        }
        try expected.validate(pdf)
        let page = try #require(pdf.page(at: 1))
        page.rotation = 90
        #expect(throws: (any Error).self) { try expected.validate(pdf) }
        page.rotation = 0
        page.setBounds(CGRect(x: 0, y: 0, width: 595, height: 842), for: .mediaBox)
        #expect(throws: (any Error).self) { try expected.validate(pdf) }
    }

    @Test("Real PPTX exports Korean glyphs, tables and slides at their original size")
    func realConversion() async throws {
        guard FileConverter.sofficePath != nil else { return }
        let work = try directory()
        defer { try? FileManager.default.removeItem(at: work) }
        let source = try fixture(in: work)
        let destination = work.appending(path: "결과.pdf")
        _ = try await FileConverter.officeToPDF(source, to: destination) { _ in }
        let pdf = try #require(PDFDocument(url: destination))
        #expect(pdf.pageCount == 2)
        #expect(pdf.page(at: 0)?.string?.contains("한글 발표자료") == true)
        #expect(pdf.page(at: 1)?.string?.contains("도표와 표") == true)
        #expect(pdf.page(at: 0)?.string?.contains("검증 결과 정상") == true)
        // Only render the title region: diagram ink must not hide blank glyphs.
        for index in 0..<pdf.pageCount {
            let page = try #require(pdf.page(at: index))
            let image = page.thumbnail(of: CGSize(width: 960, height: 540), for: .mediaBox)
            let tiff = try #require(image.tiffRepresentation)
            let bitmap = try #require(NSBitmapImageRep(data: tiff))
            var ink = 0
            for y in 35..<110 {
                for x in 35..<850 {
                    if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                       color.redComponent < 0.6, color.greenComponent < 0.6, color.blueComponent < 0.6 { ink += 1 }
                }
            }
            #expect(ink > 250, "Korean titles must have visible glyphs")
        }
        if let output = ProcessInfo.processInfo.environment["SEOUL_OFFICE_OUTPUT"] {
            let folder = URL(fileURLWithPath: output)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(contentsOf: destination).write(to: folder.appending(path: "korean-regression.pdf"), options: .atomic)
        }
    }

    @Test("A failed PPTX conversion preserves an existing destination")
    func preservesDestination() async throws {
        guard FileConverter.sofficePath != nil else { return }
        let work = try directory()
        defer { try? FileManager.default.removeItem(at: work) }
        let source = work.appending(path: "broken.pptx")
        let destination = work.appending(path: "existing.pdf")
        let original = Data("existing document".utf8)
        try Data("not a ZIP".utf8).write(to: source)
        try original.write(to: destination)
        await #expect(throws: (any Error).self) {
            _ = try await FileConverter.officeToPDF(source, to: destination) { _ in }
        }
        #expect(try Data(contentsOf: destination) == original)
    }

    @Test("Optional real PowerPoint export uses the production route and preserves its source")
    func nativeFixture() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["SEOUL_POWERPOINT_FIXTURE"], PowerPointPDFExport.installed else { return }
        let work = try directory()
        defer { try? FileManager.default.removeItem(at: work) }
        let source = URL(fileURLWithPath: path)
        let before = try Data(contentsOf: source)
        let destination = work.appending(path: "native.pdf")
        let converted = try await FileConverter.documentToPDF(source, to: destination) { _ in }
        #expect(converted.detail.contains("PowerPoint"))
        #expect(try Data(contentsOf: source) == before)
        if let output = environment["SEOUL_OFFICE_OUTPUT"] {
            let folder = URL(fileURLWithPath: output)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(contentsOf: destination).write(to: folder.appending(path: "native-user.pdf"), options: .atomic)
        }
    }
}
