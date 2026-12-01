import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

@MainActor
@Observable
final class DocumentRecognitionModel {
    var isRecognizingDocument = false
    var recognizedText = ""
    var recognizedSourceName = ""
    var recognitionStatus = "이미지나 PDF를 넣으면 글자를 뽑습니다."
    var recognitionError: String?
    var recognizedNoteText = ""
    /// Drives the save panel's file type and the hint under the result.
    var recognizedTextIsMarkdown = false
    var unreadPages: [Int] = []
    private var pageTexts: [Int: String] = [:]
    private var sourceURL: URL?
    private var recognitionTask: Task<Void, Never>?
    func recognizeDocument(fileURL: URL, removingSourceAfterwards removeSource: Bool = false, mode: DocumentRecognitionMode) {
        guard !isRecognizingDocument else {
            recognitionError = "문서를 인식하는 중입니다. 끝난 뒤에 넣어 주세요."
            return
        }
        guard DocumentRecognizer.isSupported(fileURL) else {
            recognitionError = "이미지 또는 PDF 파일만 인식할 수 있습니다."
            return
        }
        sourceURL = fileURL
        unreadPages = []
        pageTexts = [:]
        isRecognizingDocument = true
        recognitionError = nil
        recognizedNoteText = ""
        recognizedText = ""
        recognizedSourceName = fileURL.lastPathComponent
        recognizedTextIsMarkdown = mode.producesMarkdown
        recognitionStatus = mode == .precise ? "정밀 인식을 시작합니다." : "글자를 인식하고 있습니다."
        recognitionTask = Task { [weak self] in
            guard let self else { return }
            defer { if removeSource { try? FileManager.default.removeItem(at: fileURL) } }
            do {
                if mode == .precise {
                    let result = try await DocumentParsingService().parse(fileURL: fileURL) { detail in
                        await MainActor.run { self.recognitionStatus = detail }
                    }
                    self.recognizedText = result.markdown
                    self.recognitionStatus = "수식·표 정밀 인식 완료 · \(result.pageCount)쪽 · \(result.markdown.count)자"
                } else {
                    // Vision recognition is synchronous CPU work; keep it off the main actor.
                    let result = try await DocumentRecognizer.run(fileURL: fileURL) { detail in
                        await MainActor.run { self.recognitionStatus = detail }
                    }
                    try Task.checkCancellation()
                    self.pageTexts = result.pageTexts
                    self.unreadPages = result.unreadPages
                    self.recognizedText = result.text
                    let method = result.usedOpticalRecognition ? "글자 인식" : "PDF 내장 텍스트"
                    self.recognitionStatus = "\(method) 완료 · \(result.pageCount)쪽 · \(result.text.count)자"
                    if !result.unreadPages.isEmpty { self.recognitionError = "글자를 확인하지 못한 쪽: " + result.unreadPages.map(String.init).joined(separator: ", ") + " · 원본 쪽 번호를 유지했습니다." }
                }
            } catch is CancellationError {
                self.recognitionStatus = "문서 인식을 중단했습니다."
            } catch {
                self.recognitionError = error.localizedDescription
                self.recognitionStatus = ""
            }
            self.isRecognizingDocument = false
            self.recognitionTask = nil
        }
    }

    func captureScreenAndRecognize(mode: DocumentRecognitionMode) {
        guard !isRecognizingDocument else { return }
        recognitionError = nil
        recognitionStatus = "인식할 화면 영역을 드래그해 주세요."
        Task { [weak self] in
            guard let self else { return }
            do {
                guard let url = try await DocumentRecognizer.captureScreenRegion() else {
                    self.recognitionStatus = "화면 캡처를 취소했습니다."
                    return
                }
                self.recognizeDocument(fileURL: url, removingSourceAfterwards: true, mode: mode)
            } catch {
                self.recognitionError = "화면을 캡처하지 못했습니다: \(error.localizedDescription)"
                self.recognitionStatus = ""
            }
        }
    }

    func retryUnreadPages() {
        guard !isRecognizingDocument, let sourceURL, !unreadPages.isEmpty else { return }
        let selected = Set(unreadPages)
        isRecognizingDocument = true
        recognitionError = nil
        recognitionTask = Task {
            defer { isRecognizingDocument = false; recognitionTask = nil }
            do {
                let result = try await DocumentRecognizer.run(fileURL: sourceURL, pageNumbers: selected) { detail in
                    await MainActor.run { self.recognitionStatus = detail }
                }
                try Task.checkCancellation()
                pageTexts.merge(result.pageTexts) { _, fresh in fresh }
                unreadPages = result.unreadPages
                recognizedText = pageTexts.keys.sorted().map { "## \($0)쪽\n\(pageTexts[$0] ?? "")" }.joined(separator: "\n\n")
                recognitionStatus = unreadPages.isEmpty ? "모든 쪽의 글자를 확인했습니다." : "다시 인식했습니다. 확인하지 못한 쪽 \(unreadPages.count)개"
            } catch is CancellationError { recognitionStatus = "재시도를 중단했습니다. 기존 결과는 보존했습니다." }
            catch { recognitionError = error.localizedDescription }
        }
    }

    func stopDocumentRecognition() {
        guard isRecognizingDocument else { return }
        recognitionTask?.cancel()
    }

    func copyRecognizedText() {
        guard !recognizedText.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(recognizedText, forType: .string)
        recognitionStatus = "인식한 텍스트를 복사했습니다."
    }

    func copyRecognizedNote() {
        guard !recognizedNoteText.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(recognizedNoteText, forType: .string)
    }

    func saveRecognizedText() {
        guard !recognizedText.isEmpty else { return }
        let panel = NSSavePanel()
        panel.title = "인식한 텍스트 저장"
        let stem = URL(fileURLWithPath: recognizedSourceName).deletingPathExtension().lastPathComponent
        panel.nameFieldStringValue = recognizedTextIsMarkdown ? "\(stem).md" : "\(stem).txt"
        panel.allowedContentTypes = recognizedTextIsMarkdown ? [.init(filenameExtension: "md") ?? .plainText] : [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try Data(recognizedText.utf8).write(to: url, options: .atomic)
            recognitionStatus = "저장했습니다: \(url.lastPathComponent)"
        } catch {
            recognitionError = "저장하지 못했습니다: \(error.localizedDescription)"
        }
    }

}
