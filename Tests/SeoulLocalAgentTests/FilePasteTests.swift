import AppKit
import Testing
@testable import SeoulLocalAgent

@Suite("파일 붙여넣기", .serialized)
@MainActor
struct FilePasteTests {
    @Test("Finder 파일·폴더 여러 개와 한글 경로를 순서대로 받는다")
    func fileReferences() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let urls = [URL(fileURLWithPath: "/tmp/한글 문서.pdf"), URL(fileURLWithPath: "/tmp/사진 폴더", isDirectory: true)]
        #expect(board.writeObjects(urls.map { $0 as NSURL }))
        #expect(FilePaste.urls(from: board) == urls)
    }

    @Test("텍스트 파일 경로·웹 URL·이미지는 파일로 가로채지 않는다")
    func otherClipboardContents() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("/tmp/문서.pdf", forType: .string)
        #expect(FilePaste.urls(from: board).isEmpty)
        board.clearContents()
        board.writeObjects([NSURL(string: "https://example.com/file.pdf")!])
        #expect(FilePaste.urls(from: board).isEmpty)
        board.clearContents()
        board.setData(Data([0, 1, 2]), forType: .png)
        #expect(FilePaste.urls(from: board).isEmpty)
    }

    @Test("⌘V만 처리하고 다른 단축키는 보존한다")
    func shortcuts() throws {
        for (characters, flags, expected) in [
            ("v", NSEvent.ModifierFlags.command, true),
            ("v", [.command, .capsLock], true),
            ("v", [.command, .shift], false),
            ("v", [.command, .option], false),
            ("v", [.command, .control], false),
            ("v", [], false),
            ("c", [.command], false)
        ] {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: 9))
            #expect(FilePaste.isPaste(event) == expected)
        }
    }
}
