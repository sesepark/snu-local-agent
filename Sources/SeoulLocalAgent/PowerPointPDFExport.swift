import Foundation
import PDFKit

/// PowerPoint's own layout engine preserves paragraph spacing and text-box
/// fitting. LibreOffice is still useful when Office is absent, but cannot
/// promise identical layout for a PowerPoint presentation.
actor PowerPointPDFExport {
    static let shared = PowerPointPDFExport()
    static let application = "/Applications/Microsoft PowerPoint.app"
    static var installed: Bool { FileManager.default.fileExists(atPath: application) }

    // Serialise across both conversion and print preparation. An actor alone
    // would allow another export to enter while the Apple event is awaiting.
    private var tail: Task<Void, Never>?

    func export(_ source: URL, to destination: URL) async throws -> String {
        let previous = tail
        let task = Task {
            await previous?.value
            try Task.checkCancellation()
            return try await Self.perform(source, to: destination)
        }
        tail = Task { _ = try? await task.value }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func perform(_ source: URL, to destination: URL) async throws -> String {
        let geometry = try OfficePresentationGeometry.read(source)
        let fm = FileManager.default
        // Never write into another app's privacy-protected container. Supply
        // an existing output file as a file URL so PowerPoint receives file access
        // through the save Apple event, just as it receives the input on open.
        let scratch = fm.temporaryDirectory.appending(path: "SeoulPDF-\(UUID().uuidString)")
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: scratch) }
        let input = scratch.appending(path: "SeoulPDF-\(UUID().uuidString.prefix(8)).pptx")
        let output = scratch.appending(path: "output.pdf")
        try fm.copyItem(at: source, to: input)
        try Data().write(to: output, options: .atomic)
        let script = scratch.appending(path: "export.applescript")
        try exportScript.write(to: script, atomically: true, encoding: .utf8)
        do {
            _ = try await ProcessRunner().run("/usr/bin/open", ["-a", application, input.path],
                                            expectsStandardOutput: false, timeout: 15)
            _ = try await ProcessRunner().run("/usr/bin/osascript", [script.path, input.lastPathComponent, output.path],
                                            expectsStandardOutput: false, timeout: 180)
            guard let pdf = PDFDocument(url: output), pdf.pageCount > 0 else {
                throw AgentError.processFailed("PowerPoint가 PDF를 만들지 못했습니다.")
            }
            try geometry?.validate(pdf)
            try Task.checkCancellation()
            try Data(contentsOf: output, options: .mappedIfSafe).write(to: destination, options: .atomic)
            return "\(pdf.pageCount)쪽 · PowerPoint"
        } catch {
            // An interrupted osascript cannot run its error handler. Only close
            // our uniquely named copy, never the active/user presentation.
            let cleanup = scratch.appending(path: "close.applescript")
            try? closeScript.write(to: cleanup, atomically: true, encoding: .utf8)
            await Task.detached {
                _ = try? await ProcessRunner().run("/usr/bin/osascript", [cleanup.path, input.lastPathComponent],
                                                 expectsStandardOutput: false, timeout: 15)
            }.value
            try Task.checkCancellation()
            throw AgentError.processFailed("PowerPoint PDF 내보내기에 실패했습니다. PowerPoint의 확인 창과 macOS 시스템 설정 → 개인정보 보호 및 보안 → 자동화 권한을 확인해 주세요.\n\(error.localizedDescription)")
        }
    }

    // Paths are arguments, never interpolated into executable AppleScript.
    static let exportScript = """
    on run argv
        set documentName to item 1 of argv
        set outputFile to POSIX file (item 2 of argv)
        tell application "/Applications/Microsoft PowerPoint.app"
            repeat 150 times
                if exists presentation documentName then exit repeat
                delay 0.1
            end repeat
            set ownedDocument to presentation documentName
            try
                set print hidden slides of print options of ownedDocument to false
                save ownedDocument in outputFile as save as PDF
                close ownedDocument saving no
            on error errorText number errorNumber
                try
                    close ownedDocument saving no
                end try
                error errorText number errorNumber
            end try
        end tell
    end run
    """

    private static let closeScript = """
    on run argv
        tell application "/Applications/Microsoft PowerPoint.app"
            if exists presentation (item 1 of argv) then close presentation (item 1 of argv) saving no
        end tell
    end run
    """
}
