import SwiftUI

private struct NavigateSectionKey: EnvironmentKey {
    static let defaultValue: @MainActor @Sendable (AppSection) -> Void = { _ in }
}
private struct SendToToolKey: EnvironmentKey {
    static let defaultValue: @MainActor @Sendable (AppSection, [URL]) -> Void = { _, _ in }
}
extension EnvironmentValues {
    var navigateToSection: @MainActor @Sendable (AppSection) -> Void {
        get { self[NavigateSectionKey.self] } set { self[NavigateSectionKey.self] = newValue }
    }
    var sendToTool: @MainActor @Sendable (AppSection, [URL]) -> Void {
        get { self[SendToToolKey.self] } set { self[SendToToolKey.self] = newValue }
    }
}

struct ResultNextSteps: View {
    let output: URL
    @Environment(\.sendToTool) private var send
    var body: some View {
        if DocumentRecognizer.isSupported(output) { Button("문서 인식으로", systemImage: "text.viewfinder") { send(.documents, [output]) } }
        if output.pathExtension.lowercased() == "pdf" { Button("PDF 편집으로", systemImage: "doc.on.doc") { send(.pdf, [output]) } }
        if CompressionKind.of(output) != nil { Button("용량 줄이기로", systemImage: "arrow.down.right.and.arrow.up.left") { send(.compression, [output]) } }
        if MediaImporter.audioExtensions.contains(output.pathExtension.lowercased()) {
            Button("전사 대기열로", systemImage: "waveform") { send(.transcription, [output]) }
        }
    }
}

