import SwiftUI
import AppKit
import PhotosUI
import UniformTypeIdentifiers
import AVFoundation
import Combine

struct TranscriptionView: View {
    /// The recorder publishes its clock four times a second. Observing it whole
    /// redrew this entire screen — every card and the full transcript — at that rate
    /// for the length of a lecture. The screen mirrors only the two facts it lays out
    /// by; the running time is drawn by `RecordingElapsedText` on its own.
    @State private var isRecording: Bool
    @State private var recorderError: String?
    @State private var workspaceWidth: CGFloat = 0
    init(controller: AutomationController) {
        self.controller = controller
        _isRecording = State(initialValue: controller.audioRecorder.isRecording)
        _recorderError = State(initialValue: controller.audioRecorder.errorMessage)
    }

    @ObservedObject var controller: AutomationController
    @State private var showsAllRecordings = false
    @State private var showsConditions = false

    /// How many take cards to show before the list is folded. The grid used to
    /// live inside its own `ScrollView` nested in the page's — the wheel then
    /// scrolled whichever one the pointer happened to be over.
    private static let collapsedRecordingCount = 8

    /// Filtering is an explicit request for what matches, so it is never folded:
    /// hiding half of a five-result search behind 전체 보기 would be a second
    /// filter the reader did not ask for.
    private var matchingRecordings: [RecordingItem] {
        controller.recordingOrganizer.filtered(controller.recordings)
    }

    private var visibleRecordings: [RecordingItem] {
        let matching = matchingRecordings
        guard !showsAllRecordings, !controller.recordingOrganizer.isFiltering else { return matching }
        return Array(matching.prefix(Self.collapsedRecordingCount))
    }

    var body: some View {
        WorkspaceScreen(title: AppSection.transcription.title, subtitle: AppSection.transcription.subtitle) {
            if isRecording { recordingBanner }
            if let error = recorderError {
                DismissibleError(message: error) { controller.audioRecorder.dismissError() }
            }
            // 녹음이 어떻게 끝났는지. 전사가 도는 중에도 이 자리는 전사 카드와 겹치지
            // 않으므로, 강의 중에 뚜껑을 닫아 끝난 녹음도 돌아와서 읽을 수 있다.
            if let status = controller.recordingStatus, !isRecording {
                DismissibleNote(message: status, symbol: "waveform.circle.fill") { controller.recordingStatus = nil }
            }

            if !controller.processingQueue.isEmpty {
                ProcessingQueueCard(controller: controller)
                    .transition(.appCard)
            }
            if controller.isTranscribing {
                TranscriptionProgressCard(
                    step: controller.transcriptionStep,
                    detail: controller.transcriptionDetail,
                    timestamps: controller.transcriptionTimestampMode.includesTimestamps,
                    diarizing: controller.diarization.isEnabled,
                    eta: controller.transcriptionETA,
                    recognized: TranscriptionMeter.shared.recognized
                )
                .transition(.appCard)
            }

            conditions
            DisclosureGroup("영상 주소에서 가져오기") { MediaImportCard(controller: controller) }
            if workspaceWidth >= 900 {
                HStack(alignment: .top, spacing: Spacing.l) {
                    library.frame(width: 280)
                    VStack(alignment: .leading, spacing: Spacing.l) {
                        if let recording = controller.selectedRecording { selectedRecordingPanel(recording) }
                        // Same rule as the narrow layout: no empty 전사 원문 card, with a
                        // 복사 button that copies nothing, beside the placeholder below.
                        if !controller.selectedTranscript.isEmpty { results }
                    }.frame(maxWidth: .infinity)
                }
            } else {
                if let recording = controller.selectedRecording { selectedRecordingPanel(recording) }
                if !controller.selectedTranscript.isEmpty { results }
                library
            }

            if let error = controller.transcriptionError {
                DismissibleError(message: error) { controller.transcriptionError = nil }
            }

            if controller.selectedTranscript.isEmpty {
                EmptyResults(symbol: "text.quote", message: controller.recordings.isEmpty
                             ? "아직 녹음이 없습니다.\n툴바에서 녹음을 시작하거나 파일을 드롭하세요."
                             : "보관함에서 녹음을 고르고 전사 대기열에 추가하세요.")
            }
        }
        .fileInputTarget { urls in
            for url in urls { controller.transcribe(fileURL: url) }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { workspaceWidth = $0 }
        .animation(.appContent, value: controller.selectedRecordingID)
        .animation(.appContent, value: controller.isTranscribing)
        .animation(.appContent, value: controller.processingQueue.map(\.id))
        .animation(.appContent, value: isRecording)
        .onReceive(controller.audioRecorder.$isRecording.removeDuplicates()) { isRecording = $0 }
        .onReceive(controller.audioRecorder.$errorMessage.removeDuplicates()) { recorderError = $0 }
        .animation(.appContent, value: controller.recordingStatus)
        .animation(.appContent, value: controller.transcriptionError)
        .toolbar {
            ToolbarItem {
                Menu("보관함", systemImage: "ellipsis") {
                    Button("새로 고침", systemImage: "arrow.clockwise") { controller.refreshRecordings() }
                    Button("Voice Memos 폴더 연결…", systemImage: "folder.badge.plus") { controller.chooseVoiceMemosFolder() }
                } 
                .help("녹음 보관함을 다시 읽거나 Voice Memos 폴더를 연결합니다")
            }
            ToolbarItem {
                if controller.isTranscribing {
                    Button("전사 중단", systemImage: "stop.fill") { controller.stopTranscription() }
                        .tint(.red)
                        .toolbarKeepsTitle()
                        .help("실행 중인 음성 인식을 중단합니다")
                }
            }
            ToolbarSpacer(.flexible)
            ToolbarItem {
                FileSelectionMenu { chooseFilesForTranscription(startingAt: $0) }
            }
            ToolbarItem {
                Button(isRecording ? "녹음 중지" : "녹음 시작",
                       systemImage: isRecording ? "stop.circle.fill" : "record.circle") {
                    controller.toggleRecording()
                }
                .buttonStyle(.glassProminent)
                .tint(isRecording ? .red : .snuBlue)
                .toolbarKeepsTitle()
                .help(isRecording ? "녹음을 끝내고 보관함에 넣습니다" : "이 Mac의 마이크로 바로 녹음합니다")
            }
        }
    }

    // MARK: 녹음 중

    private var recordingBanner: some View {
        HStack(spacing: Spacing.l) {
            Image(systemName: "waveform")
                .font(.system(size: 30, weight: .medium))
                .symbolEffect(.variableColor.iterative, options: .repeating)
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: Spacing.xs) {
                HStack(spacing: Spacing.s) {
                    Circle().fill(.red).frame(width: 8, height: 8)
                    Text("녹음 중").font(.headline).foregroundStyle(.red)
                }
                RecordingElapsedText(recorder: controller.audioRecorder)
                    .font(.system(size: 30, weight: .semibold, design: .rounded))
                    .monospacedDigit()
            }
            Spacer()
            Button("녹음 중지", systemImage: "stop.circle.fill") { controller.toggleRecording() }
                .buttonStyle(.borderedProminent)
                .tint(.red)
        }
        .padding(Spacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.red.opacity(0.10), in: RoundedRectangle(cornerRadius: Radius.panel, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.panel, style: .continuous)
                .strokeBorder(Color.red.opacity(0.25))
        )
        .transition(.appCard)
    }

    // MARK: 넣기

    private func chooseFilesForTranscription(startingAt directory: URL? = nil) {
        let panel = NSOpenPanel()
        panel.title = "전사할 오디오 또는 영상 선택"
        panel.directoryURL = directory
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.audio, .movie]
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { controller.transcribe(fileURL: url) }
    }

    // MARK: 이번 전사 조건

    private var conditions: some View {
        DisclosureGroup(isExpanded: $showsConditions) {
            VStack(alignment: .leading, spacing: Spacing.m) {
                LabeledContent("음성 인식") {
                    Picker("음성 인식", selection: $controller.asrModel) {
                        ForEach(ASRModelChoice.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 320)
                }
                Text(controller.asrModel.explanation).font(.caption).foregroundStyle(.secondary)
                LabeledContent("화자 구분") {
                    Picker("화자 구분", selection: $controller.diarization) {
                        ForEach(DiarizationChoice.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 320)
                }
                Text(controller.diarization.explanation).font(.caption).foregroundStyle(.secondary)
                LabeledContent("시간 표시") {
                    Picker("시간 표시", selection: $controller.transcriptionTimestampMode) {
                        ForEach(TranscriptionTimestampMode.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 320)
                }
                LabeledContent("언어") {
                    Picker("언어", selection: $controller.transcriptionLanguage) {
                        ForEach(TranscriptionLanguage.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 320)
                }
                Text("여기서 바꾼 값은 설정의 기본값과 같은 값입니다.")
                    .font(.caption).foregroundStyle(.tertiary)
            }
            .disabled(controller.isTranscribing)
            .padding(.top, Spacing.s)
        } label: {
            HStack(spacing: Spacing.s) {
                Label("전사 조건", systemImage: "slider.horizontal.3").font(.headline)
                Spacer()
                Text("\(controller.asrModel.title)  /  \(controller.diarization.title)  /  \(controller.transcriptionLanguage.title)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(Spacing.l)
        .glassPanel()
        .animation(.appControl, value: showsConditions)
    }

    // MARK: 보관함

    private var library: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack(spacing: Spacing.s) {
                Label("녹음 보관함", systemImage: "tray.2").font(.headline)
                Text(controller.recordingOrganizer.isFiltering
                     ? "\(matchingRecordings.count) / \(controller.recordings.count)개"
                     : controller.recordingLibraryStatus)
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if !controller.recordingOrganizer.isFiltering, controller.recordings.count > Self.collapsedRecordingCount {
                    Button(showsAllRecordings ? "접기" : "전체 \(controller.recordings.count)개 보기") {
                        showsAllRecordings.toggle()
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
            }
            if !controller.recordings.isEmpty { RecordingFilterBar(organizer: controller.recordingOrganizer) }
            if controller.recordings.isEmpty {
                EmptyResults(symbol: "waveform", message: "보관함이 비어 있습니다.\n녹음을 시작하거나 Voice Memos 폴더를 연결하세요.")
            } else if visibleRecordings.isEmpty {
                EmptyResults(symbol: "magnifyingglass", message: "조건에 맞는 녹음이 없습니다.")
            } else if controller.recordingOrganizer.groupsByTag {
                ForEach(controller.recordingOrganizer.grouped(visibleRecordings), id: \.tag) { group in
                    VStack(alignment: .leading, spacing: Spacing.s) {
                        HStack(spacing: Spacing.xs) {
                            Image(systemName: group.tag == RecordingOrganizer.untaggedGroup ? "tray" : "tag.fill")
                                .imageScale(.small)
                                .foregroundStyle(group.tag == RecordingOrganizer.untaggedGroup ? AnyShapeStyle(.tertiary) : AnyShapeStyle(Color.snuBlueLabel))
                            Text(group.tag).font(.callout.weight(.semibold))
                            Text("\(group.recordings.count)").font(.caption).foregroundStyle(.secondary)
                        }
                        grid(group.recordings)
                    }
                }
            } else {
                grid(visibleRecordings)
            }
        }
        .animation(.appContent, value: showsAllRecordings)
        .animation(.appContent, value: controller.recordings.map(\.id))
        .animation(.appContent, value: controller.recordingOrganizer.selectedTags)
        .animation(.appContent, value: controller.recordingOrganizer.groupsByTag)
    }

    private func grid(_ recordings: [RecordingItem]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: Spacing.m)], spacing: Spacing.m) {
            ForEach(recordings) { recording in
                RecordingCard(controller: controller, recording: recording)
            }
        }
    }

    @ViewBuilder
    private func selectedRecordingPanel(_ recording: RecordingItem) -> some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack(spacing: Spacing.s) {
                Label(controller.recordingOrganizer.displayTitle(for: recording), systemImage: "checkmark.circle.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Color.snuBlueLabel)
                    .lineLimit(1)
                Spacer()
                if !recording.isLocallyAvailable {
                    Button(controller.downloadingRecordingIDs.contains(recording.id) ? "다운로드 확인 중" : "iCloud 녹음 받기", systemImage: "icloud.and.arrow.down") {
                        controller.requestVoiceMemoDownload(recording)
                    }
                    .buttonStyle(.bordered)
                    .disabled(controller.downloadingRecordingIDs.contains(recording.id))
                    .help("iCloud에만 있는 녹음을 이 Mac으로 내려받습니다")
                }
                Button("전사 대기열 추가", systemImage: "text.badge.plus") { controller.transcribe(recording: recording) }
                    .buttonStyle(.borderedProminent)
                    .tint(.snuBlue)
                    .disabled(!recording.isLocallyAvailable)
                    .help("현재 전사 조건으로 이 녹음을 대기열에 넣습니다")
            }
            RecordingPlaybackBar(player: controller.recordingPlayer, recording: recording)
            Divider()
            RecordingLabelEditor(organizer: controller.recordingOrganizer, recording: recording)
        }
        .padding(Spacing.l)
        .glassPanel()
        .transition(.appCard)
    }

    // MARK: 결과

    @ViewBuilder
    private var results: some View {
        if let transcript = controller.selectedTranscriptRun, let recording = controller.selectedRecording {
            HStack {
                Picker("전사 버전", selection: Binding(
                    get: { controller.selectedTranscriptRunID ?? transcript.id },
                    set: { controller.selectTranscript($0) }
                )) {
                    ForEach(controller.transcriptRuns(for: recording)) { run in
                        Text(Self.transcriptVersionLabel(run)).tag(run.id)
                    }
                }
                .frame(maxWidth: 520)
                Spacer()
                Text(transcript.settings.displayName).font(.caption).foregroundStyle(.secondary)
            }

            OverviewSection {
                VStack(alignment: .leading, spacing: Spacing.s) {
                    HStack(spacing: Spacing.s) {
                        Label("\(controller.organizationKind.title) · \(controller.organizationDetailLevel.title)", systemImage: "slider.horizontal.3")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        if let eta = controller.organizationETA {
                            Text("약 \(Self.durationString(eta)) 남음").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        }
                        if controller.isOrganizingTranscript { ProgressView().controlSize(.small) }
                        Button("AI 자동요약", systemImage: "sparkles") {
                            controller.organizeSelectedTranscript()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.snuBlue)
                        .help(TranscriptOrganizer.actionHelp(controller.summaryModel, subject: "이 전사"))
                    }
                    if controller.isOrganizingTranscript || !controller.organizationDetail.isEmpty {
                        Text(controller.organizationDetail).font(.caption).foregroundStyle(.secondary)
                    }
                    if let error = controller.organizationError {
                        DismissibleError(message: error) { controller.organizationError = nil }
                    }
                }
            } label: {
                Label("AI 정리", systemImage: "sparkles").font(.headline).foregroundStyle(Color.snuBlueLabel)
            }

            if let selected = controller.selectedOrganizationRun {
                OverviewSection {
                    VStack(alignment: .leading, spacing: Spacing.m) {
                        HStack {
                            Picker("정리 버전", selection: Binding(
                                get: { controller.selectedOrganizationRunID ?? selected.id },
                                set: { controller.selectedOrganizationRunID = $0 }
                            )) {
                                ForEach(controller.organizationRuns(for: transcript)) { run in
                                    Text("\(run.kind.title) · \(run.completedAt.formatted(date: .abbreviated, time: .shortened))").tag(run.id)
                                }
                            }
                            .labelsHidden().frame(maxWidth: 320)
                            Spacer()
                            Button("복사", systemImage: "doc.on.doc", action: controller.copySelectedOrganization)
                                .buttonStyle(.bordered)
                        }
                        Text(selected.text)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, Spacing.xs)
                    }
                } label: {
                    Label("AI 정리 결과", systemImage: "text.document.fill").font(.headline)
                }
                .transition(.appCard)
            }
        }

        OverviewSection {
            VStack(alignment: .leading, spacing: Spacing.m) {
                HStack {
                    Text("선택한 전사 버전").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("복사", systemImage: "doc.on.doc", action: controller.copyTranscription)
                        .buttonStyle(.bordered)
                }
                Text(controller.selectedTranscript)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, Spacing.xs)
            }
        } label: {
            Label("전사 원문", systemImage: "quote.bubble").font(.headline)
        }
    }

    static func durationString(_ seconds: TimeInterval) -> String {
        String(format: "%02d:%02d", Int(seconds) / 60, Int(seconds) % 60)
    }

    private static func transcriptVersionLabel(_ run: TranscriptRun) -> String {
        if run.isLegacy { return "이전 전사 · 조건 미상" }
        return "\(run.completedAt.formatted(date: .abbreviated, time: .shortened)) · \(run.settings.asrModel?.title ?? "모델 미상") · \(Int(run.duration))초"
    }
}

/// One take in the 녹음 보관함 grid.
/// Search, tag chips and grouping for 녹음 보관함.
///
/// Fifty recordings sorted only by date is a pile; this is what turns it into a
/// library. The chips are the tags actually in use, so the bar stays empty until
/// there is something to filter by rather than presenting an empty apparatus.
struct RecordingFilterBar: View {
    @ObservedObject var organizer: RecordingOrganizer
    @State private var showsTagManager = false

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(spacing: Spacing.m) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("이름·태그로 찾기", text: $organizer.search)
                    .textFieldStyle(.plain)
                if !organizer.search.isEmpty {
                    Button("지우기", systemImage: "xmark.circle.fill") { organizer.search = "" }
                        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.tertiary)
                }
                Divider().frame(height: 16)
                Toggle("태그별로 묶기", isOn: $organizer.groupsByTag)
                    .toggleStyle(.checkbox)
                    .font(.callout)
                    .disabled(organizer.allTags.isEmpty)
                if !organizer.allTags.isEmpty {
                    Button("태그 정리", systemImage: "tag") { showsTagManager = true }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .help("태그 이름을 바꾸거나 지웁니다")
                }
            }
            // Before the first tag exists this bar is a search box and a disabled
            // checkbox, with the only way in — select a take, scroll to the panel
            // — nowhere on screen. One line fixes that.
            if organizer.allTags.isEmpty {
                Text("녹음을 하나 고르면 아래에서 이름을 붙이고 과목·주제 태그를 달 수 있습니다.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Spacing.xs) {
                        ForEach(organizer.allTags, id: \.self) { tag in
                            let isOn = organizer.selectedTags.contains(tag)
                            Button {
                                organizer.toggleFilter(tag)
                            } label: {
                                HStack(spacing: 4) {
                                    Text(tag).font(.caption.weight(.medium))
                                    Text("\(organizer.count(of: tag))").font(.caption2).foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(isOn ? AnyShapeStyle(Color.snuBlue.opacity(0.18)) : AnyShapeStyle(.quaternary), in: Capsule())
                                .overlay(Capsule().strokeBorder(isOn ? Color.snuBlue : .clear))
                            }
                            .buttonStyle(.plain)
                        }
                        if organizer.isFiltering {
                            Button("초기화") { organizer.clearFilter() }
                                .buttonStyle(.link).font(.caption)
                        }
                    }
                    .padding(.vertical, 1)
                }
            }
        }
        .padding(.horizontal, Spacing.l)
        .padding(.vertical, Spacing.s)
        .glassPanel(Radius.card)
        .sheet(isPresented: $showsTagManager) { RecordingTagManager(organizer: organizer) }
    }
}

/// Renaming a tag in one place rather than on every recording that carries it.
struct RecordingTagManager: View {
    @ObservedObject var organizer: RecordingOrganizer
    @Environment(\.dismiss) private var dismiss
    @State private var editing: String?
    @State private var draft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            Text("태그 정리").font(.headline)
            Text("이름을 바꾸면 이 태그를 쓰는 녹음 전체에 반영됩니다. 녹음 파일 자체는 건드리지 않습니다.")
                .font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(organizer.allTags, id: \.self) { tag in
                        HStack(spacing: Spacing.s) {
                            if editing == tag {
                                TextField("태그 이름", text: $draft)
                                    .textFieldStyle(.roundedBorder)
                                    .onSubmit { commit(tag) }
                                Button("확인") { commit(tag) }.buttonStyle(.borderedProminent).tint(.snuBlue)
                                Button("취소") { editing = nil }
                            } else {
                                Text(tag).font(.callout)
                                Text("녹음 \(organizer.count(of: tag))개").font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Button("이름 바꾸기") { editing = tag; draft = tag }.buttonStyle(.borderless)
                                Button("지우기", role: .destructive) { organizer.deleteTag(tag) }.buttonStyle(.borderless)
                            }
                        }
                        .padding(.vertical, Spacing.xs)
                        Divider()
                    }
                }
            }
            .frame(maxHeight: 260)
            HStack {
                Spacer()
                Button("닫기") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(Spacing.l)
        .frame(width: 420)
    }

    private func commit(_ tag: String) {
        organizer.renameTag(tag, to: draft)
        editing = nil
    }
}

/// The name-and-tags editor for one recording.
struct RecordingLabelEditor: View {
    @ObservedObject var organizer: RecordingOrganizer
    let recording: RecordingItem

    @State private var name = ""
    @State private var newTag = ""
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(spacing: Spacing.s) {
                Text("이름").font(.caption.weight(.semibold)).foregroundStyle(.secondary).frame(width: 32, alignment: .leading)
                TextField(recording.title, text: $name)
                    .textFieldStyle(.roundedBorder)
                    .focused($nameFocused)
                    .onSubmit { organizer.rename(recording, to: name) }
                if organizer.hasCustomTitle(recording) {
                    Button("원래 이름", systemImage: "arrow.uturn.backward") {
                        name = ""
                        organizer.rename(recording, to: "")
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .help("파일 이름인 \(recording.title)(으)로 되돌립니다")
                }
            }
            HStack(alignment: .top, spacing: Spacing.s) {
                Text("태그").font(.caption.weight(.semibold)).foregroundStyle(.secondary).frame(width: 32, alignment: .leading)
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    let tags = organizer.tags(for: recording.id)
                    if !tags.isEmpty {
                        HStack(spacing: Spacing.xs) {
                            ForEach(tags, id: \.self) { tag in
                                HStack(spacing: 3) {
                                    Text(tag).font(.caption.weight(.medium))
                                    Button("지우기", systemImage: "xmark") { organizer.removeTag(tag, from: recording.id) }
                                        .labelStyle(.iconOnly).buttonStyle(.plain)
                                        .font(.system(size: 8, weight: .bold))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(Color.snuBlue.opacity(0.16), in: Capsule())
                            }
                        }
                    }
                    HStack(spacing: Spacing.s) {
                        TextField("과목이나 주제 (쉼표로 여러 개)", text: $newTag)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 260)
                            .onSubmit { commitTags() }
                        Button("추가") { commitTags() }
                            .buttonStyle(.bordered)
                            .disabled(RecordingTag.parse(newTag).isEmpty || tags.count >= RecordingTag.maxPerRecording)
                        // Reusing a tag already in the library beats retyping it
                        // and beats creating a near-duplicate by accident.
                        let unused = organizer.allTags.filter { existing in
                            !tags.contains { RecordingTag.key($0) == RecordingTag.key(existing) }
                        }
                        if !unused.isEmpty {
                            Menu {
                                ForEach(unused.prefix(20), id: \.self) { tag in
                                    Button(tag) { organizer.addTag(tag, to: recording.id) }
                                }
                            } label: {
                                Label("기존 태그", systemImage: "tag")
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                        }
                    }
                }
            }
        }
        .onAppear { name = organizer.labels(for: recording.id).title }
        .onChange(of: recording.id) { _, _ in name = organizer.labels(for: recording.id).title }
        // The field is torn down when the panel closes or the selection moves,
        // and neither of those ever moves focus, so committing on focus loss
        // alone would throw the typed name away.
        .onChange(of: nameFocused) { _, focused in if !focused { organizer.rename(recording, to: name) } }
        .onDisappear { organizer.rename(recording, to: name) }
    }

    private func commitTags() {
        for tag in RecordingTag.parse(newTag) { organizer.addTag(tag, to: recording.id) }
        newTag = ""
    }
}

struct RecordingCard: View {
    @ObservedObject var controller: AutomationController
    let recording: RecordingItem
    @State private var isHovering = false

    private var isSelected: Bool { controller.selectedRecordingID == recording.id }

    var body: some View {
        Button {
            controller.selectRecording(recording)
        } label: {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                HStack(spacing: Spacing.xs) {
                    Image(systemName: recording.source == .app ? "mic.fill" : "waveform")
                        .foregroundStyle(recording.source == .app ? AnyShapeStyle(Color.snuBlueLabel) : AnyShapeStyle(.secondary))
                    Text(recording.source.rawValue).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    if !recording.isLocallyAvailable {
                        Label(controller.downloadingRecordingIDs.contains(recording.id) ? "확인 중" : "iCloud",
                              systemImage: "icloud.and.arrow.down")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                    Spacer()
                    if controller.transcribingRecordingID == recording.id {
                        ProgressView().controlSize(.small).tint(.snuBlue)
                    }
                    let runCount = controller.transcriptRuns(for: recording).count
                    if runCount > 0 {
                        Label("\(runCount)", systemImage: "doc.on.doc.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                            .help("이 녹음의 전사본 \(runCount)개")
                    }
                }
                Text(controller.recordingOrganizer.displayTitle(for: recording))
                    .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                let tags = controller.recordingOrganizer.tags(for: recording.id)
                if !tags.isEmpty {
                    HStack(spacing: 3) {
                        ForEach(tags.prefix(3), id: \.self) { tag in
                            Text(tag)
                                .font(.caption2.weight(.medium))
                                .lineLimit(1)
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .background(Color.snuBlue.opacity(0.16), in: Capsule())
                        }
                        if tags.count > 3 {
                            Text("+\(tags.count - 3)").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                HStack(spacing: Spacing.xs) {
                    Image(systemName: "calendar").imageScale(.small)
                    Text(recording.date.formatted(date: .abbreviated, time: .shortened))
                    Spacer()
                    Image(systemName: "clock").imageScale(.small)
                    Text(TranscriptionView.durationString(recording.duration)).monospacedDigit()
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            .padding(Spacing.m)
            .frame(maxWidth: .infinity, minHeight: 88, alignment: .leading)
            .contentCard(Radius.card, selected: isSelected)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .scaleEffect(isHovering ? 1.012 : 1)
        .animation(.appControl, value: isHovering)
        .animation(.appControl, value: isSelected)
        .accessibilityLabel("\(recording.title), \(recording.source.rawValue)")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .contextMenu {
            if !recording.isLocallyAvailable {
                Button("iCloud 녹음 받기", systemImage: "icloud.and.arrow.down") { controller.requestVoiceMemoDownload(recording) }
                    .disabled(controller.downloadingRecordingIDs.contains(recording.id))
                Divider()
            }
            Button("전사 대기열 추가", systemImage: "text.badge.plus") { controller.transcribe(recording: recording) }
                .disabled(!recording.isLocallyAvailable)
            Divider()
            // Tagging from the grid, so filing a run of takes does not mean
            // selecting each one and scrolling down to the panel.
            let tags = controller.recordingOrganizer.tags(for: recording.id)
            Menu("태그") {
                ForEach(controller.recordingOrganizer.allTags, id: \.self) { tag in
                    let isOn = tags.contains { RecordingTag.key($0) == RecordingTag.key(tag) }
                    Button(isOn ? "✓ \(tag)" : tag) {
                        if isOn {
                            controller.recordingOrganizer.removeTag(tag, from: recording.id)
                        } else {
                            controller.recordingOrganizer.addTag(tag, to: recording.id)
                        }
                    }
                }
                if controller.recordingOrganizer.allTags.isEmpty {
                    Text("아직 만든 태그가 없습니다. 녹음을 고르면 아래에서 붙일 수 있습니다.")
                }
            }
            Button("이 녹음 열기", systemImage: "arrow.right.circle") { controller.selectRecording(recording) }
            if recording.source == .app {
                Divider()
                Button("파일 이름 변경…", systemImage: "pencil") { RenameRecordingPanel.present(recording: recording, controller: controller) }
                Button("휴지통으로 이동", systemImage: "trash", role: .destructive) { controller.delete(recording) }
            }
        }
    }
}


/// The 재생바 for the selected take: play/pause, ±15초 이동 and a scrubber that
/// seeks inside the recording. It observes the player directly rather than going
/// through the controller, so the position update ten times a second repaints
/// this row alone instead of the whole 녹음 전사 window.
struct RecordingPlaybackBar: View {
    @ObservedObject var player: RecordingPlayer
    let recording: RecordingItem
    /// Non-nil only while the thumb is held, so the running take cannot drag the
    /// slider out from under the pointer.
    @State private var scrubTime: TimeInterval?

    private var isPlaying: Bool { player.isPlaying(recording) }
    private var duration: TimeInterval { player.duration(of: recording) }
    private var position: TimeInterval { scrubTime ?? player.position(of: recording) }

    private var scrubBinding: Binding<Double> {
        Binding(get: { min(position, max(duration, 0.1)) }, set: { scrubTime = $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Button {
                    player.toggle(recording)
                } label: {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .frame(width: 13, height: 13)
                }
                .buttonStyle(.bordered)
                .help(isPlaying ? "일시정지" : "재생")
                .accessibilityLabel(isPlaying ? "일시정지" : "재생")
                Button { player.skip(recording, by: -15) } label: { Image(systemName: "gobackward.15") }
                    .buttonStyle(.borderless)
                    .help("15초 뒤로")
                    .accessibilityLabel("15초 뒤로")
                Button { player.skip(recording, by: 15) } label: { Image(systemName: "goforward.15") }
                    .buttonStyle(.borderless)
                    .help("15초 앞으로")
                    .accessibilityLabel("15초 앞으로")
                Text(position.playbackTimeLabel)
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    .frame(minWidth: 38, alignment: .trailing)
                Slider(value: scrubBinding, in: 0...max(duration, 0.1)) { isEditing in
                    if isEditing {
                        scrubTime = player.position(of: recording)
                    } else if let scrubTime {
                        player.seek(recording, to: scrubTime)
                        self.scrubTime = nil
                    }
                }
                .controlSize(.small)
                .accessibilityLabel("재생 위치")
                Text("-\(max(0, duration - position).playbackTimeLabel)")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    .frame(minWidth: 44, alignment: .leading)
            }
            .disabled(!recording.isLocallyAvailable)
            if let error = player.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(.horizontal, Spacing.m)
        .padding(.vertical, Spacing.s)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: Radius.small, style: .continuous))
    }
}

enum RenameRecordingPanel {
    @MainActor
    static func present(recording: RecordingItem, controller: AutomationController) {
        let alert = NSAlert()
        alert.messageText = "녹음 이름 변경"
        alert.informativeText = "이 앱에서 만든 녹음 파일의 이름을 변경합니다."
        let field = NSTextField(string: recording.title)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "변경")
        alert.addButton(withTitle: "취소")
        if alert.runModal() == .alertFirstButtonReturn { controller.rename(recording, to: field.stringValue) }
    }
}

struct ProcessingQueueCard: View {
    @ObservedObject var controller: AutomationController

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack(spacing: Spacing.s) {
                Label("작업 대기열", systemImage: "tray.full.fill")
                    .font(.headline)
                Spacer()
                Text("\(controller.processingQueue.count)개")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.snuBlueLabel)
                    .padding(.horizontal, Spacing.s)
                    .padding(.vertical, Spacing.xs)
                    .background(Color.snuBlue.opacity(0.12), in: Capsule())
                    .monospacedDigit()
                if !controller.waitingProcessingItems.isEmpty {
                    Button("대기 항목 지우기") { controller.clearWaitingProcessingItems() }
                        .buttonStyle(.link)
                        .font(.caption)
                        .help("아직 시작하지 않은 항목을 모두 제거합니다")
                }
            }

            if let active = controller.activeProcessingItem {
                ProcessingQueueRow(item: active, status: "처리 중", isActive: true) {
                    controller.cancelProcessingItem(active.id)
                }
                .transition(.appCard)
            }

            ForEach(Array(controller.waitingProcessingItems.enumerated()), id: \.element.id) { index, item in
                ProcessingQueueRow(item: item, status: "대기 \(index + 1)번", isActive: false) {
                    controller.cancelProcessingItem(item.id)
                }
                .transition(.appCard)
            }
        }
        .padding(Spacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassPanel()
        .animation(.appContent, value: controller.activeProcessingItemID)
        .animation(.appContent, value: controller.processingQueue.map(\.id))
    }
}

struct ProcessingQueueRow: View {
    let item: ProcessingQueueItem
    let status: String
    let isActive: Bool
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: Spacing.m) {
            ZStack {
                Circle().fill(isActive ? AnyShapeStyle(Color.snuBlue.opacity(0.16)) : AnyShapeStyle(.quaternary))
                if isActive {
                    ProgressView().controlSize(.small).tint(.snuBlue)
                } else {
                    Image(systemName: item.kind.symbol).foregroundStyle(.secondary)
                }
            }
            .frame(width: 34, height: 34)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: Spacing.xs) {
                    Text(item.title).font(.callout.weight(.medium)).lineLimit(1)
                    Text(item.kind.title)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(item.kind == .transcription ? Color.snuBlueLabel : Color.purple)
                }
                Text(item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: Spacing.s)
            Text(status)
                .font(.caption.weight(isActive ? .semibold : .regular))
                .foregroundStyle(isActive ? Color.snuBlueLabel : .secondary)
            Button(action: cancel) {
                Image(systemName: isActive ? "stop.circle.fill" : "xmark.circle.fill")
                    .foregroundStyle(isActive ? Color.red : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(isActive ? "현재 작업 중단" : "대기열에서 제거")
            .accessibilityLabel(isActive ? "현재 작업 중단" : "대기열에서 제거")
        }
        .padding(.horizontal, Spacing.m)
        .padding(.vertical, Spacing.s)
        .background(
            isActive ? Color.snuBlue.opacity(0.08) : Color.clear,
            in: RoundedRectangle(cornerRadius: Radius.small, style: .continuous)
        )
    }
}

struct TranscriptionProgressCard: View {
    let step: Int
    let detail: String
    let timestamps: Bool
    let diarizing: Bool
    let eta: TimeInterval?
    /// 0…1 of recognition, as the runner reports it after each chunk.
    var recognized: Double? = nil

    /// Out of 4, like the step marks. Recognition is nearly the whole job, so it
    /// fills the stretch up to the next stage that actually runs — to 3/4 without
    /// 화자 분리, which is skipped — instead of the bar sitting at 2/4 throughout.
    private var barValue: Double {
        let step = min(step, 4)
        guard step == 2, let recognized else { return Double(step) }
        return 1 + recognized * (diarizing ? 1 : 2)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack {
                Label("전사 진행 중", systemImage: "waveform.badge.magnifyingglass")
                    .font(.headline)
                    .foregroundStyle(Color.snuBlueLabel)
                Spacer()
                Text("\(min(step, 4)) / 4").font(.caption.weight(.medium)).foregroundStyle(.secondary).monospacedDigit()
            }
            if let eta {
                Label("약 \(Self.etaString(eta)) 남음", systemImage: "clock")
                    .font(.caption.weight(.medium)).foregroundStyle(.secondary).monospacedDigit()
            } else if step == 1 {
                Text("예상 시간 계산 중").font(.caption).foregroundStyle(.secondary)
            }
            ProgressView(value: barValue, total: 4).tint(.snuBlue)
            HStack(spacing: Spacing.s) {
                ProgressPill(title: "준비", isActive: step == 1, isDone: step > 1)
                ProgressPill(title: timestamps ? "음성·시간" : "음성 인식", isActive: step == 2, isDone: step > 2)
                ProgressPill(title: diarizing ? "화자 분리" : "화자 건너뜀", isActive: step == 3, isDone: step > 3)
                ProgressPill(title: "결과", isActive: step == 4, isDone: false)
            }
            Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
        .padding(Spacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassPanel()
        .animation(.appControl, value: step)
    }

    private static func etaString(_ seconds: TimeInterval) -> String {
        let rounded = max(0, Int(seconds.rounded()))
        return rounded >= 60 ? "\(rounded / 60)분 \(rounded % 60)초" : "\(rounded)초"
    }
}

/// The running time of a take, on its own. The recorder publishes it four times
/// a second, and only this text should redraw at that rate.
struct RecordingElapsedText: View {
    @ObservedObject var recorder: AudioRecorder

    var body: some View {
        Text(TranscriptionView.durationString(recorder.elapsed))
    }
}

struct ProgressPill: View {
    let title: String
    let isActive: Bool
    let isDone: Bool

    var body: some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: isDone ? "checkmark" : (isActive ? "circle.inset.filled" : "circle")).imageScale(.small)
            Text(title).lineLimit(1)
        }
        .font(.caption2.weight(isActive ? .semibold : .regular))
        .foregroundStyle(isDone ? .green : (isActive ? Color.snuBlueLabel : .secondary))
        .frame(maxWidth: .infinity)
        .padding(.vertical, Spacing.xs + 2)
        .background(isActive ? Color.snuBlue.opacity(0.12) : .clear, in: Capsule())
    }
}

struct ProgressStep: View {
    let title: String
    let isCurrent: Bool
    let isDone: Bool

    var body: some View {
        HStack(spacing: Spacing.s) {
            Image(systemName: isDone ? "checkmark.circle.fill" : (isCurrent ? "circle.inset.filled" : "circle"))
                .foregroundStyle(isDone ? Color.green : (isCurrent ? Color.snuBlueLabel : Color.secondary))
            Text(title).font(.caption).foregroundStyle(isCurrent ? .primary : .secondary)
        }
    }
}

struct MediaImportCard: View {
    @ObservedObject var controller: AutomationController

    private var toolsMissing: Bool { MediaImporter.ytDLPPath == nil || MediaImporter.ffmpegPath == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Label("영상에서 가져오기", systemImage: "play.rectangle.on.rectangle")
                .font(.headline)
            Text("강의 영상 주소를 붙여넣으면 오디오만 이 Mac으로 내려받아 전사 대기열에 넣습니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: Spacing.s) {
                TextField("https://…", text: $controller.mediaURLText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { controller.importMediaFromURL() }
                    .disabled(controller.isImportingMedia || toolsMissing)
                if controller.isImportingMedia {
                    Button("중단", systemImage: "stop.fill") { controller.stopMediaImport() }
                        .buttonStyle(.bordered)
                        .tint(.red)
                        .help("내려받기를 중단합니다")
                } else {
                    Button("가져오기", systemImage: "arrow.down.circle") { controller.importMediaFromURL() }
                        .buttonStyle(.borderedProminent)
                        .tint(.snuBlue)
                        .disabled(toolsMissing || controller.mediaURLText.trimmingCharacters(in: .whitespaces).isEmpty)
                        .help("이 주소의 오디오만 내려받아 전사 대기열에 넣습니다")
                }
            }
            if controller.isImportingMedia || !controller.mediaImportStatus.isEmpty {
                HStack(spacing: Spacing.s) {
                    if controller.isImportingMedia { ProgressView().controlSize(.small) }
                    Text(controller.mediaImportStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .transition(.appBanner)
            }
            if let error = controller.mediaImportError {
                DismissibleError(message: error) { controller.mediaImportError = nil }
            }
            if toolsMissing {
                Label("yt-dlp와 ffmpeg가 필요합니다 · 터미널에서 `brew install yt-dlp ffmpeg`", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(Spacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassPanel()
        .animation(.appContent, value: controller.isImportingMedia)
        .animation(.appContent, value: controller.mediaImportError)
    }
}


