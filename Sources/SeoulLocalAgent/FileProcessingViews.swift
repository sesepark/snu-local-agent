import SwiftUI
import AppKit
import PhotosUI
import UniformTypeIdentifiers
import AVFoundation
import Combine

struct DocumentRecognitionView: View {
    @ObservedObject var controller: AutomationController

    var body: some View {
        WorkspaceScreen(title: AppSection.documents.title, subtitle: AppSection.documents.subtitle) {

            HStack(spacing: Spacing.s) {
                if !controller.recognizedSourceName.isEmpty {
                    Text(controller.recognizedSourceName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Text("·").font(.caption).foregroundStyle(.tertiary)
                }
                Text(controller.recognitionStatus).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if !controller.documentRecognition.unreadPages.isEmpty {
                    Button("확인 못 한 쪽 재시도") { controller.documentRecognition.retryUnreadPages() }
                        .disabled(controller.isRecognizingDocument)
                }
            }

            if let error = controller.recognitionError {
                DismissibleError(message: error) { controller.recognitionError = nil }
            }

            if controller.recognizedText.isEmpty && controller.recognizedNoteText.isEmpty && !controller.isRecognizingDocument {
                EmptyResults(symbol: "text.viewfinder", message: "아직 인식한 문서가 없습니다.\n창에 파일을 드롭하거나 상단에서 화면 영역을 캡처하세요.")
            }

            if !controller.recognizedText.isEmpty {
                OverviewSection {
                    VStack(alignment: .leading, spacing: Spacing.m) {
                        HStack(spacing: Spacing.s) {
                            Button("AI로 정리", systemImage: "sparkles") { controller.organizeRecognizedText() }
                                .buttonStyle(.borderedProminent)
                                .tint(.snuBlue)
                                .disabled(controller.isOrganizingTranscript)
                                .help(TranscriptOrganizer.actionHelp(controller.summaryModel, subject: "인식한 텍스트"))
                            Button("복사", systemImage: "doc.on.doc", action: controller.copyRecognizedText)
                                .buttonStyle(.bordered)
                            Button("텍스트로 저장…", systemImage: "square.and.arrow.down", action: controller.saveRecognizedText)
                                .buttonStyle(.bordered)
                            Spacer()
                            if controller.isOrganizingTranscript { ProgressView().controlSize(.small) }
                        }
                        if controller.isOrganizingTranscript || !controller.organizationDetail.isEmpty {
                            Text(controller.organizationDetail).font(.caption).foregroundStyle(.secondary)
                        }
                        Text(controller.recognizedText)
                            .font(controller.recognizedTextIsMarkdown ? .body.monospaced() : .body)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, Spacing.xs)
                    }
                } label: {
                    Label(
                        controller.recognizedTextIsMarkdown ? "인식한 Markdown (수식은 LaTeX)" : "인식한 텍스트",
                        systemImage: controller.recognizedTextIsMarkdown ? "function" : "doc.plaintext"
                    ).font(.headline)
                }
                .transition(.appCard)
            }

            if !controller.recognizedNoteText.isEmpty {
                OverviewSection {
                    VStack(alignment: .leading, spacing: Spacing.m) {
                        HStack {
                            Spacer()
                            Button("복사", systemImage: "doc.on.doc", action: controller.copyRecognizedNote)
                                .buttonStyle(.bordered)
                        }
                        Text(controller.recognizedNoteText)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, Spacing.xs)
                    }
                } label: {
                    Label("AI 정리 결과", systemImage: "sparkles").font(.headline).foregroundStyle(Color.snuBlueLabel)
                }
                .transition(.appCard)
            }
        }
        .fileInputTarget(isEnabled: !controller.isRecognizingDocument) { urls in
            guard !controller.isRecognizingDocument, let url = urls.first else { return }
            controller.recognizeDocument(fileURL: url)
            if urls.count > 1 {
                controller.recognitionError = "문서 인식은 한 번에 한 개만 처리합니다. 첫 번째 파일만 인식했고 나머지 \(urls.count - 1)개는 넣지 않았습니다."
            }
        }
        .animation(.appContent, value: controller.recognizedText)
        .animation(.appContent, value: controller.recognizedNoteText)
        .animation(.appContent, value: controller.recognitionError)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("인식 방식", selection: $controller.documentMode) {
                    ForEach(DocumentRecognitionMode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .disabled(controller.isRecognizingDocument)
                .help(controller.documentMode.detail)
            }
            ToolbarSpacer(.flexible)
            ToolbarItem {
                FileSelectionMenu { chooseFile(startingAt: $0) }
                    .disabled(controller.isRecognizingDocument)
                    .help("인식할 이미지 또는 PDF를 고릅니다")
            }
            ToolbarItem {
                if controller.isRecognizingDocument {
                    Button("중단", systemImage: "stop.fill") { controller.stopDocumentRecognition() }
                        .tint(.red)
                        .toolbarKeepsTitle()
                        .help("인식을 중단합니다")
                } else {
                    Button("화면 영역 캡처", systemImage: "camera.viewfinder") { controller.captureScreenAndRecognize() }
                        .buttonStyle(.glassProminent)
                        .tint(.snuBlue)
                        .toolbarKeepsTitle()
                        .help("화면의 일부를 끌어 선택해 바로 인식합니다")
                }
            }
        }
    }

    private func chooseFile(startingAt directory: URL? = nil) {
        let panel = NSOpenPanel()
        panel.title = "인식할 이미지 또는 PDF 선택"
        panel.directoryURL = directory
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.pdf, .image]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        controller.recognizeDocument(fileURL: url)
    }
}

// MARK: - 누끼 따기

/// Built from the same pieces as every other tool screen: the name in the title
/// bar, the import action in the toolbar, a workspace-wide drop target, a
/// caption status line, then results.
struct CutoutView: View {
    @ObservedObject var controller: AutomationController

    private let columns = [GridItem(.adaptive(minimum: 220), spacing: Spacing.l)]

    var body: some View {
        WorkspaceScreen(title: AppSection.cutout.title, subtitle: AppSection.cutout.subtitle) {
            backgroundPicker

            HStack(spacing: Spacing.s) {
                Text(controller.cutoutStatus).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text(controller.mattingModel.title).font(.caption).foregroundStyle(.tertiary)
            }

            if let error = controller.cutoutError {
                DismissibleError(message: error) { controller.cutoutError = nil }
            }

            if controller.cutoutItems.isEmpty {
                EmptyResults(symbol: "person.and.background.dotted", message: "아직 누끼를 딴 사진이 없습니다.\n창에 사진을 드롭하거나 상단에서 골라 주세요.")
            } else {
                LazyVGrid(columns: columns, spacing: Spacing.l) {
                    ForEach(controller.cutoutItems) { item in
                        CutoutCard(controller: controller, item: item)
                            .transition(.appCard)
                    }
                }
            }
            ToolHistoryPanel(tool: "Cutout", isBusy: controller.isRemovingBackground) { controller.removeBackground(fileURLs: $0) }
        }
        .fileInputTarget(isEnabled: !controller.isRemovingBackground) { controller.removeBackground(fileURLs: $0) }
        .animation(.appContent, value: controller.cutoutItems.map(\.id))
        .animation(.appContent, value: controller.cutoutError)
        .toolbar {
            ToolbarItem {
                Menu("결과", systemImage: "ellipsis") {
                    if !controller.selectedCutoutIDs.isEmpty {
                        Button("선택한 결과 저장…", systemImage: "square.and.arrow.down.on.square") { controller.saveSelectedCutouts() }
                            .disabled(!controller.cutoutItems.contains { controller.selectedCutoutIDs.contains($0.id) && $0.isFinished })
                        Button("선택한 \(controller.selectedCutoutIDs.count)개 삭제", systemImage: "trash", role: .destructive) { controller.deleteSelectedCutouts() }
                            .disabled(controller.isRemovingBackground)
                        Button("선택 해제", systemImage: "xmark.circle") { controller.selectedCutoutIDs.removeAll() }
                        Divider()
                    }
                    Button("완료 결과 모두 선택", systemImage: "checkmark.circle") { controller.selectAllCutouts() }
                        .disabled(!controller.cutoutItems.contains(where: \.isFinished))
                    Button("모두 저장…", systemImage: "square.and.arrow.down.on.square") { controller.saveAllCutouts() }
                        .disabled(!controller.cutoutItems.contains(where: \.isFinished))
                    Button("목록 비우기", systemImage: "trash", role: .destructive) { controller.clearCutouts() }
                        .disabled(controller.cutoutItems.isEmpty || controller.isRemovingBackground)
                }
                .help("누끼 결과를 한꺼번에 저장하거나 목록을 비웁니다")
            }
            ToolbarSpacer(.flexible)
            ToolbarItem {
                if controller.isRemovingBackground {
                    Button("중단", systemImage: "stop.fill") { controller.stopBackgroundRemoval() }
                        .tint(.red)
                        .toolbarKeepsTitle()
                        .help("남은 사진 처리를 중단합니다")
                } else {
                    FileSelectionMenu(title: "사진 선택…") { choosePhotos(startingAt: $0) }
                        .buttonStyle(.glassProminent)
                        .tint(.snuBlue)
                        .toolbarKeepsTitle()
                        .help("누끼를 딸 사진을 고릅니다 · 여러 장 가능")
                }
            }
        }
    }

    private var backgroundPicker: some View {
        HStack(spacing: Spacing.m) {
            Text("배경").font(.callout).foregroundStyle(.secondary)
            Picker("배경", selection: $controller.cutoutBackground) {
                ForEach(CutoutBackground.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 340)
            .help("누끼 뒤에 깔 배경입니다. 저장할 때 함께 적용됩니다")
            if controller.cutoutBackground == .custom {
                ColorPicker("배경색", selection: $controller.cutoutCustomColor, supportsOpacity: false)
                    .labelsHidden()
                    .transition(.opacity)
            }
            Spacer()
        }
        .animation(.appControl, value: controller.cutoutBackground)
    }

    private func choosePhotos(startingAt directory: URL? = nil) {
        let panel = NSOpenPanel()
        panel.title = "누끼를 딸 사진 선택"
        panel.directoryURL = directory
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        controller.removeBackground(fileURLs: panel.urls)
    }

    /// Every provider is collected before starting, so a multi-photo drop runs
    /// as one batch through the warm model instead of several rejected calls.
}


struct CutoutCard: View {
    @ObservedObject var controller: AutomationController
    let item: CutoutItem
    @State private var preview: CGImage?
    @State private var showsEditor = false
    @State private var isHovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            ZStack {
                CheckerboardBackground()
                if let image = preview {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .padding(6)
                } else if case .failed = item.state {
                    Image(systemName: "exclamationmark.triangle").font(.title).foregroundStyle(.red)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(height: 170)
            .clipShape(RoundedRectangle(cornerRadius: Radius.small, style: .continuous))
            .overlay(alignment: .topTrailing) {
                if item.isFinished {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption2.weight(.semibold))
                        .padding(5)
                        .background(.thinMaterial, in: Circle())
                        .padding(6)
                        .opacity(isHovering ? 1 : 0.55)
                }
            }
            // A 170-point card is too small to judge a cutout edge, so the picture
            // itself is the way into the large view.
            .onTapGesture { if item.isFinished { showsEditor = true } }
            .onHover { isHovering = $0 }
            .scaleEffect(isHovering && item.isFinished ? 1.012 : 1)
            .animation(.appControl, value: isHovering)
            .help(item.isFinished ? "클릭하면 크게 보고 자르기·뒤집기를 할 수 있습니다" : "")
            .accessibilityLabel("\(item.source.lastPathComponent) 누끼 결과")
            .accessibilityAddTraits(item.isFinished ? .isButton : [])

            HStack(spacing: Spacing.xs) {
                Text(item.source.lastPathComponent).font(.caption).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: Spacing.xs)
                if let preview {
                    // The card shows a thumbnail, so the real size of what would be
                    // saved is otherwise invisible.
                    Text(pixelSizeText(preview)).font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            if let summary = item.edit.summary {
                Label(summary, systemImage: "crop").font(.caption2).foregroundStyle(Color.snuBlueLabel).lineLimit(1)
            }
            Text(item.statusText)
                .font(.caption2)
                .foregroundStyle(isFailed ? Color.red : .secondary)
                .lineLimit(2)
            if item.isFinished {
                // One primary action plus a menu, rather than three equal buttons
                // fighting for a 220-point row.
                HStack(spacing: Spacing.s) {
                    Button("크게 보기", systemImage: "arrow.up.left.and.arrow.down.right") { showsEditor = true }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("크게 보고 자르기·뒤집기")
                    Spacer(minLength: Spacing.xs)
                    Menu {
                        Button("복사", systemImage: "doc.on.doc") { controller.copyCutout(item) }
                        Button("저장…", systemImage: "square.and.arrow.down") { controller.saveCutout(item) }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("복사하거나 파일로 저장합니다")
                    .accessibilityLabel("이 누끼의 추가 동작")
                }
            }
        }
        .padding(Spacing.m)
        .contentCard(Radius.card, selected: controller.selectedCutoutIDs.contains(item.id))
        .overlay(alignment: .topLeading) {
            Button { controller.toggleCutoutSelection(item.id) } label: {
                Image(systemName: controller.selectedCutoutIDs.contains(item.id) ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(controller.selectedCutoutIDs.contains(item.id) ? Color.snuBlueLabel : .secondary)
                    .padding(8)
            }
            .buttonStyle(.plain)
            .help("한꺼번에 저장하거나 삭제하도록 선택")
        }
        .task(id: previewKey) { await loadPreview() }
        .sheet(isPresented: $showsEditor) {
            PhotoEditorSheet(
                title: item.source.lastPathComponent,
                subtitle: "누끼 결과",
                load: { [output = item.output, choice = controller.cutoutBackground, custom = controller.cutoutCustomColorComponents] in
                    guard let output else { return nil }
                    return CutoutComposer.preview(of: output, maxPixel: 1800, background: choice.color(custom: custom))
                },
                edit: Binding(
                    get: { item.edit },
                    set: { controller.updateCutoutEdit(item.id, to: $0) }
                ),
                showsCheckerboard: controller.cutoutBackground == .transparent
            )
        }
    }

    private var isFailed: Bool { if case .failed = item.state { true } else { false } }

    /// The thumbnail is downscaled, so its own size says nothing; this reports what
    /// the exported PNG will actually be.
    private func pixelSizeText(_ preview: CGImage) -> String {
        guard let output = item.output, let full = CutoutComposer.size(of: output) else {
            return "\(preview.width)×\(preview.height)"
        }
        let size = item.edit.resultSize(of: full)
        return "\(Int(size.width))×\(Int(size.height))"
    }

    /// Rebuilt only when the cutout or the chosen background actually changes,
    /// and always off the main thread: a phone photo is big enough that doing
    /// this per redraw would stutter the whole tab.
    private var previewKey: String {
        let colour = controller.cutoutBackground == .custom
            ? AutomationController.hex(from: controller.cutoutCustomColor)
            : ""
        return "\(item.output?.path ?? "")|\(controller.cutoutBackground.rawValue)|\(colour)|\(item.edit)"
    }

    private func loadPreview() async {
        guard let output = item.output else {
            preview = nil
            return
        }
        let choice = controller.cutoutBackground
        let custom = controller.cutoutCustomColorComponents
        let edit = item.edit
        preview = await Task.detached(priority: .userInitiated) {
            CutoutComposer.preview(of: output, maxPixel: 640, background: choice.color(custom: custom), edit: edit)
        }.value
    }
}


// MARK: - 용량 줄이기

/// Built from the same pieces as `CutoutView`: the name in the title bar, the
/// primary action in the toolbar, a drop well first in the body, a caption
/// status line and a card grid. What is different is where files come *from* —
/// the Photos library and the folders they actually live in — and the
/// before/after numbers.
struct FileCompressionView: View {
    @ObservedObject var controller: AutomationController
    @State private var photoSelection: [PhotosPickerItem] = []

    private let columns = [GridItem(.adaptive(minimum: 240), spacing: Spacing.l)]

    var body: some View {
        WorkspaceScreen(title: AppSection.compression.title, subtitle: AppSection.compression.subtitle) {
            statusLine
            settings

            if controller.compressionItems.isEmpty {
                EmptyResults(symbol: "arrow.down.right.and.arrow.up.left", message: "아직 줄인 파일이 없습니다.\n창에 파일을 드롭하거나 상단에서 사진 앱·파일을 고르세요.")
            } else {
                LazyVGrid(columns: columns, spacing: Spacing.l) {
                    ForEach(controller.compressionItems) { item in
                        CompressionCard(controller: controller, item: item)
                            .transition(.appCard)
                    }
                }
            }
            ToolHistoryPanel(tool: "Compress", isBusy: controller.isCompressing) { controller.compress(fileURLs: $0) }
        }
        .fileInputTarget(isEnabled: !controller.isCompressing) { controller.compress(fileURLs: $0) }
        .animation(.appContent, value: controller.compressionItems.map(\.id))
        .animation(.appContent, value: controller.compressionError)
        .onChange(of: photoSelection) { _, selection in
            guard !selection.isEmpty else { return }
            importFromPhotos(selection)
        }
        .toolbar {
            ToolbarItem {
                Menu("결과", systemImage: "ellipsis") {
                    if !controller.selectedCompressionIDs.isEmpty {
                        Button("선택한 결과 저장…", systemImage: "square.and.arrow.down.on.square") { controller.saveSelectedCompressed() }
                            .disabled(!controller.compressionItems.contains { controller.selectedCompressionIDs.contains($0.id) && $0.isFinished })
                        Button("선택한 \(controller.selectedCompressionIDs.count)개 삭제", systemImage: "trash", role: .destructive) { controller.deleteSelectedCompressed() }
                            .disabled(controller.isCompressing)
                        Button("선택 해제", systemImage: "xmark.circle") { controller.selectedCompressionIDs.removeAll() }
                        Divider()
                    }
                    Button("완료 결과 모두 선택", systemImage: "checkmark.circle") { controller.selectAllCompressed() }
                        .disabled(!controller.compressionItems.contains(where: \.isFinished))
                    Button("모두 저장…", systemImage: "square.and.arrow.down.on.square") { controller.saveAllCompressed() }
                        .disabled(!controller.compressionItems.contains(where: \.isFinished))
                    Button("목록 비우기", systemImage: "trash", role: .destructive) { controller.clearCompression() }
                        .disabled(controller.compressionItems.isEmpty || controller.isCompressing)
                }
                .help("줄인 파일을 한꺼번에 저장하거나 목록을 비웁니다")
            }
            ToolbarItem {
                // Editing a photo puts its card back to 대기 중; this is how the
                // new version actually gets made. Prominent only when something
                // is genuinely waiting for it.
                Button("다시 실행", systemImage: "arrow.clockwise") { controller.recompress() }
                    .disabled(controller.compressionItems.isEmpty || controller.isCompressing)
                    .tint(controller.hasPendingCompression ? Color.snuBlue : nil)
                    .help(controller.hasPendingCompression
                          ? "편집한 사진이 아직 반영되지 않았습니다 · 지금 다시 실행합니다"
                          : "목록의 파일을 현재 설정으로 다시 처리합니다")
            }
            ToolbarSpacer(.flexible)
            ToolbarItem {
                FileSelectionMenu(recent: controller.lastCompressionSaveFolder) { choose(startingAt: $0) }
                    .disabled(controller.isCompressing)
                    .help("줄일 파일이나 폴더를 고릅니다")
            }
            ToolbarItem {
                if controller.isCompressing {
                    Button("중단", systemImage: "stop.fill") { controller.stopCompression() }
                        .tint(.red)
                        .toolbarKeepsTitle()
                        .help("남은 파일 처리를 중단합니다")
                } else {
                    PhotosPicker(selection: $photoSelection, matching: .any(of: [.images, .videos])) {
                        Label("사진 앱에서", systemImage: "photo.stack")
                    }
                    .buttonStyle(.glassProminent)
                    .tint(.snuBlue)
                    .help("사진 보관함에서 직접 고릅니다 · 사진 권한 없이 동작합니다")
                    .toolbarKeepsTitle()
                }
            }
        }
    }

    // MARK: 설정

    private var settings: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 360), alignment: .leading)], alignment: .leading, spacing: Spacing.m) {
                LabeledContent("방식") {
                    Picker("방식", selection: $controller.compressionMode) {
                        ForEach(CompressionMode.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 200)
                }
                .fixedSize()

                if controller.compressionMode == .level {
                    LabeledContent("정도") {
                        Picker("정도", selection: $controller.compressionLevel) {
                            ForEach(CompressionLevel.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 220)
                    }
                    .fixedSize()
                } else {
                    LabeledContent("목표") {
                        Picker("목표", selection: $controller.compressionTargetBytes) {
                            ForEach(Self.targetChoices, id: \.bytes) { Text($0.title).tag($0.bytes) }
                        }
                        .labelsHidden()
                        .frame(width: 140)
                    }
                    .fixedSize()
                }

            }
            .disabled(controller.isCompressing)
            .animation(.appControl, value: controller.compressionMode)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 360), alignment: .leading)], alignment: .leading, spacing: Spacing.m) {
                Picker("사진 형식", selection: $controller.compressionImageFormat) {
                    ForEach(ImageOutputFormat.allCases) { format in
                        Text(format == .webp && !ImageOutputFormat.isWebPAvailable ? "WebP (brew install webp 필요)" : format.title)
                            .tag(format)
                    }
                }
                .frame(maxWidth: 260)

                Picker("영상 코덱", selection: $controller.compressionVideoCodec) {
                    ForEach(VideoOutputCodec.allCases) { Text($0.title).tag($0) }
                }
                .frame(maxWidth: 260)

            }
            .disabled(controller.isCompressing)

            Text(InlineMarkup.attributed(explanation))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Spacing.l)
        .glassPanel()
    }

    /// Says out loud what the current combination will actually do, including
    /// the two cases that would otherwise look like bugs: PNG ignoring the
    /// quality steps, and WebP needing a Homebrew package.
    private var explanation: String {
        var lines: [String] = []
        if controller.compressionMode == .level {
            lines.append(controller.compressionLevel.detail)
        } else {
            lines.append("각 파일을 목표 용량 아래로 맞춥니다. 사진은 품질을 자동으로 탐색하고 영상은 비트레이트를 계산합니다.")
        }
        if controller.compressionImageFormat == .png {
            lines.append("PNG는 무손실이라 단계는 해상도만 바꿉니다. 용량을 줄이려면 JPEG·HEIC·WebP·AVIF를 고르세요.")
        }
        if controller.compressionImageFormat == .webp, !ImageOutputFormat.isWebPAvailable {
            lines.append("WebP로 저장하려면 터미널에서 `brew install webp`를 실행해 주세요.")
        }
        if MediaImporter.ffmpegPath == nil {
            lines.append("영상을 압축하려면 `brew install ffmpeg`가 필요합니다.")
        }
        return lines.joined(separator: " ")
    }

    static let targetChoices: [(title: String, bytes: Int)] = [
        ("500 KB", 512_000), ("1 MB", 1_048_576), ("2 MB", 2_097_152),
        ("5 MB", 5_242_880), ("10 MB", 10_485_760), ("25 MB", 26_214_400),
    ]

    // MARK: 진행 상황

    @ViewBuilder
    private var statusLine: some View {
        if controller.isCompressing || !controller.compressionItems.isEmpty {
            VStack(alignment: .leading, spacing: Spacing.s) {
                if controller.isCompressing {
                    ProgressView(value: controller.compressionProgressValue).tint(.snuBlue)
                }
                HStack(spacing: Spacing.m) {
                    Text(controller.compressionCountText)
                        .font(.callout.weight(.medium))
                        .monospacedDigit()
                    if !controller.compressionETAString.isEmpty {
                        Label(controller.compressionETAString, systemImage: "clock.arrow.circlepath")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Spacer()
                    if !controller.compressionSavingsText.isEmpty {
                        Text(controller.compressionSavingsText)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(Color.snuBlueLabel)
                            .monospacedDigit()
                    }
                }
            }
            .padding(Spacing.m)
            .glassPanel(Radius.card)
            .transition(.appCard)
        }
        Text(controller.compressionStatus).font(.caption).foregroundStyle(.secondary)
        if let error = controller.compressionError {
            DismissibleError(message: error) { controller.compressionError = nil }
        }
    }

    // MARK: 입력 처리

    private func choose(startingAt directory: URL?) {
        let panel = NSOpenPanel()
        panel.title = "용량을 줄일 파일 선택"
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.directoryURL = directory
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        controller.compress(fileURLs: panel.urls)
    }

    /// Every provider is collected before starting, so a multi-file drop runs as
    /// one batch with one estimate rather than several rejected calls.
    /// `PhotosPicker` runs out of process, so this reaches the library without
    /// asking for photo permission and without adding anything to Info.plist.
    /// Items arrive as files rather than as `Data` so a two-gigabyte recording
    /// never has to sit in memory.
    private func importFromPhotos(_ selection: [PhotosPickerItem]) {
        photoSelection = []
        Task { @MainActor in
            controller.reportCompressionStatus("사진 앱에서 \(selection.count)개를 가져오는 중")
            var urls: [URL] = []
            for item in selection {
                if let picked = try? await item.loadTransferable(type: PickedFile.self) {
                    urls.append(picked.url)
                }
            }
            guard !urls.isEmpty else {
                controller.compressionError = "사진 앱에서 파일을 가져오지 못했습니다."
                return
            }
            controller.compress(fileURLs: urls)
        }
    }
}


struct CompressionCard: View {
    @ObservedObject var controller: AutomationController
    let item: CompressionItem
    @State private var preview: CGImage?
    @State private var showsEditor = false
    @State private var isHovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            thumbnail
            HStack(spacing: Spacing.xs) {
                Image(systemName: item.kind.symbol).font(.caption2).foregroundStyle(.secondary)
                Text(item.source.lastPathComponent).font(.caption).lineLimit(1).truncationMode(.middle)
            }
            Text(item.sizeText)
                .font(.caption.weight(.medium))
                .foregroundStyle(item.isFinished ? Color.snuBlueLabel : .secondary)
                .monospacedDigit()
            if !item.specText.isEmpty {
                Text(item.specText).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            if let summary = item.edit.summary {
                Label(summary, systemImage: "crop").font(.caption2).foregroundStyle(Color.snuBlueLabel).lineLimit(1)
            }
            if item.isFailed || item.note != nil || !item.isFinished {
                Text(item.statusText)
                    .font(.caption2)
                    .foregroundStyle(item.isFailed ? Color.red : .secondary)
                    .lineLimit(2)
            }
            actions
        }
        .padding(Spacing.m)
        .contentCard(Radius.card, selected: controller.selectedCompressionIDs.contains(item.id))
        .overlay(alignment: .topLeading) {
            Button { controller.toggleCompressionSelection(item.id) } label: {
                Image(systemName: controller.selectedCompressionIDs.contains(item.id) ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(controller.selectedCompressionIDs.contains(item.id) ? Color.snuBlueLabel : .secondary)
                    .padding(8)
            }
            .buttonStyle(.plain)
            .help("한꺼번에 저장하거나 삭제하도록 선택")
        }
        .task(id: previewKey) { await loadPreview() }
        .sheet(isPresented: $showsEditor) {
            PhotoEditorSheet(
                title: item.source.lastPathComponent,
                subtitle: item.originalDetail,
                // The source, not the result: the edit is applied while compressing,
                // so what the user frames here is what goes into that pass.
                load: { [source = item.source] in
                    try? ImageCompressor.decode(source, maxPixel: 1800).image
                },
                edit: Binding(
                    get: { item.edit },
                    set: { controller.updateCompressionEdit(item.id, to: $0) }
                )
            )
        }
    }

    /// One visible action at most, with the rest behind a menu: three equal
    /// buttons never fitted a 240-point card without wrapping.
    @ViewBuilder
    private var actions: some View {
        if item.kind == .image || item.isFinished {
            HStack(spacing: Spacing.s) {
                if item.kind == .image {
                    // Photos only: cropping a PDF or a video is a different job and
                    // this editor cannot show either of them.
                    Button("편집…", systemImage: "crop") { showsEditor = true }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(controller.isCompressing)
                        .help("자르기·뒤집기를 하고 다시 실행하면 반영됩니다")
                }
                Spacer(minLength: Spacing.xs)
                if item.isFinished {
                    Menu {
                        Button("저장…", systemImage: "square.and.arrow.down") { controller.saveCompressed(item) }
                        Button("복사", systemImage: "doc.on.doc") { controller.copyCompressed(item) }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("결과를 저장하거나 복사합니다")
                    .accessibilityLabel("이 파일의 추가 동작")
                }
            }
        }
    }

    private var thumbnail: some View {
        ZStack {
            RoundedRectangle(cornerRadius: Radius.small, style: .continuous).fill(.quaternary.opacity(0.6))
            if let preview {
                Image(decorative: preview, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .padding(6)
            } else if item.isFailed {
                Image(systemName: "exclamationmark.triangle").font(.title).foregroundStyle(.red)
            } else {
                Image(systemName: item.kind.symbol).font(.title).foregroundStyle(.tertiary)
            }
            if case .working(let fraction) = item.state {
                VStack {
                    Spacer()
                    ProgressView(value: fraction).tint(.snuBlue).padding(.horizontal, 10).padding(.bottom, 8)
                }
            }
        }
        .frame(height: 150)
        .clipShape(RoundedRectangle(cornerRadius: Radius.small, style: .continuous))
        .onTapGesture { if item.kind == .image && !controller.isCompressing { showsEditor = true } }
        .onHover { isHovering = $0 }
        .scaleEffect(isHovering && item.kind == .image ? 1.012 : 1)
        .animation(.appControl, value: isHovering)
        .help(item.kind == .image ? "클릭하면 크게 보고 자르기·뒤집기를 할 수 있습니다" : "")
        .accessibilityLabel("\(item.source.lastPathComponent) 미리보기")
    }

    /// Rebuilt only when the result actually changes, and always off the main
    /// thread: these are full-size photos and video frames.
    private var previewKey: String { item.output?.path ?? item.source.path }

    private func loadPreview() async {
        preview = await CompressionThumbnail.image(for: item, maxPixel: 640)
    }
}


