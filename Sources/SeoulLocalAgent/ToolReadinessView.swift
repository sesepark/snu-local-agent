import SwiftUI
import AppKit

struct ToolReadinessView: View {
    let section: AppSection
    @AppStorage("documentRecognitionMode") private var documentMode = DocumentRecognitionMode.vision.rawValue
    @AppStorage("audioCleanupMethod") private var audioMethod = AudioCleanupMethod.gate.rawValue
    @AppStorage("upscaleModel") private var upscaleModel = UpscaleModel.realESRGANx2.rawValue
    @AppStorage("mattingModel") private var mattingModel = MattingModelChoice.highResolution.rawValue
    private var requirement: (ready: Bool, title: String, command: String)? {
        switch section {
        case .documents where documentMode == DocumentRecognitionMode.precise.rawValue:
            return (FileManager.default.isExecutableFile(atPath: DocumentParsingService.executable), "정밀 문서 인식", ProjectRoot.setupCommand("setup-docparse-env.sh"))
        case .audioCleanup where audioMethod == AudioCleanupMethod.model.rawValue:
            return (MediaDaemon.isInstalled, "소리 다듬기 AI", ProjectRoot.setupCommand("setup-media-env.sh"))
        case .upscale where upscaleModel != UpscaleModel.lanczos.rawValue:
            return (MediaDaemon.isInstalled, "화질 올리기 AI", ProjectRoot.setupCommand("setup-media-env.sh"))
        case .cutout where (MattingModelChoice(rawValue: mattingModel) ?? .highResolution).usesPythonRunner:
            return (FileManager.default.isExecutableFile(atPath: MattingDaemon.executable), "누끼 AI", ProjectRoot.setupCommand("setup-matting-env.sh"))
        case .transcription:
            let environment = FileManager.default.isExecutableFile(atPath: ProjectRoot.resolving(".venv-transcription/bin/python"))
            let ffmpeg = MediaImporter.ffmpegPath != nil
            let command = !environment ? ProjectRoot.setupCommand("setup-transcription-env.sh") : !ffmpeg ? "brew install ffmpeg" : ""
            return (environment && ffmpeg, "전사", command)
        // 아래 둘은 없을 때만 말한다. 사진·PDF 변환과 압축은 이것들 없이도 되므로, 있을 때까지
        // "준비됨"을 띄우면 무엇이 준비됐다는 것인지 읽히지 않는다.
        case .convert where FileConverter.sofficePath == nil:
            return (false, "문서 변환(LibreOffice)", "brew install --cask libreoffice")
        case .compression where MediaImporter.ffmpegPath == nil:
            return (false, "영상 압축(ffmpeg)", "brew install ffmpeg")
        default: return nil
        }
    }
    var body: some View {
        if let requirement {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: requirement.ready ? "checkmark.circle" : "exclamationmark.triangle")
                    .foregroundStyle(requirement.ready ? Color.secondary : .orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text(requirement.ready ? requirement.title + " 실행 환경 준비됨" : requirement.title + " 실행 환경이 필요합니다").font(.caption)
                    Text(requirement.ready ? "모델 준비 여부는 실행 시 확인하며, 첫 실행에는 모델을 내려받을 수 있습니다." : requirement.command)
                        .font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Spacer()
                if !requirement.ready {
                    Button("안내 복사") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(requirement.command, forType: .string) }
                        .controlSize(.small)
                }
            }.padding(10).contentCard()
        }
    }
}
