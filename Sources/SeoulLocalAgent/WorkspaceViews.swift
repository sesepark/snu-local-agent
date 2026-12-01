import SwiftUI
import AppKit
import PhotosUI
import UniformTypeIdentifiers
import AVFoundation
import Combine

struct MenuContentView: View {
    @ObservedObject private var recorder: AudioRecorder
    @ObservedObject private var dictation: DictationController
    init(controller: AutomationController) {
        self.controller = controller
        self.recorder = controller.audioRecorder
        self.dictation = controller.dictation
    }

    @ObservedObject var controller: AutomationController
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack(spacing: Spacing.m) {
                Image(systemName: controller.isRunning ? "arrow.triangle.2.circlepath.circle.fill" : "graduationcap.circle.fill")
                    .font(.title2)
                    .foregroundStyle(Color.snuBlueLabel)
                    .symbolEffect(.rotate, options: .repeating, isActive: controller.isRunning)
                VStack(alignment: .leading, spacing: 1) {
                    Text("서울대 로컬 에이전트").font(.headline)
                    Text(controller.phase.rawValue).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }

            Divider()

            VStack(alignment: .leading, spacing: Spacing.s) {
                ProgressView(value: controller.progressValue).tint(.snuBlue)
                VStack(alignment: .leading, spacing: 5) {
                    ProgressStep(title: "새 항목 수집", isCurrent: controller.phase == .collecting, isDone: controller.phase == .classifying || controller.phase == .writing || controller.phase == .completed)
                    ProgressStep(title: "로컬 모델 로드 · 분류", isCurrent: controller.phase == .classifying, isDone: controller.phase == .writing || controller.phase == .completed)
                    ProgressStep(title: "보관함에 저장", isCurrent: controller.phase == .writing, isDone: controller.phase == .completed)
                    ProgressStep(title: "모델 메모리 해제", isCurrent: false, isDone: controller.phase == .completed)
                }
                Text(controller.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let error = controller.errorMessage {
                    Text(error).font(.caption).foregroundStyle(.red).lineLimit(3)
                }
                Button(controller.isRunning ? "중지" : "인박스 정리 시작",
                       systemImage: controller.isRunning ? "stop.fill" : "tray.full.fill") {
                    controller.isRunning ? controller.stopBriefing() : controller.startBriefing()
                }
                .buttonStyle(.bordered)
                .tint(controller.isRunning ? .red : .snuBlue)
                .controlSize(.small)
            }
            .padding(Spacing.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassPanel(Radius.card)

            // 창을 닫아도 녹음은 계속 돈다 — 이 앱은 메뉴 막대에 남는 앱이니 그것이 맞다.
            // 다만 창이 없으면 멈출 방법도, 돌고 있다는 표시도 없었다. 강의 하나가 통째로
            // 마이크를 열어 둔 채 남는 길이라 여기에 둔다. 녹음 중이 아니면 나오지 않는다.
            if controller.audioRecorder.isRecording {
                HStack(spacing: Spacing.m) {
                    Image(systemName: "record.circle.fill")
                        .foregroundStyle(Color.red)
                        .frame(width: 16)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("녹음 중").font(.subheadline)
                        Text(controller.audioRecorder.elapsed.playbackTimeLabel)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Spacer()
                    Button("중지") { controller.toggleRecording() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .tint(.red)
                }
                .padding(Spacing.m)
                .frame(maxWidth: .infinity, alignment: .leading)
                .glassPanel(Radius.card)
            }

            HStack(spacing: Spacing.m) {
                Image(systemName: controller.dictation.isRecording ? "mic.fill" : "mic")
                    .foregroundStyle(controller.dictation.isRecording ? AnyShapeStyle(Color.red) : AnyShapeStyle(Color.snuBlueLabel))
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text("받아쓰기").font(.subheadline)
                    Text(controller.dictation.status)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                if controller.dictation.isTranscribing {
                    ProgressView().controlSize(.small)
                } else {
                    Button(controller.dictation.isRecording ? "중지" : "시작") { controller.dictation.toggle() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .tint(controller.dictation.isRecording ? .red : nil)
                }
            }
            .padding(Spacing.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassPanel(Radius.card)

            if let error = controller.dictation.errorMessage {
                Text(error).font(.caption2).foregroundStyle(.red).lineLimit(2)
            }

            Divider()

            HStack(spacing: Spacing.s) {
                Button("앱 열기", systemImage: "macwindow") {
                    dismiss()
                    DispatchQueue.main.async {
                        openWindow(id: "main")
                        NSApp.activate()
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.snuBlue)
                Button("설정…", systemImage: "gearshape") {
                    dismiss()
                    DispatchQueue.main.async { openSettings() }
                }
                .buttonStyle(.bordered)
                .help("⌘, 로도 열 수 있습니다")
                // 코드를 고쳐 번들을 다시 만든 뒤 끄고 켜는 일이 잦다. 끄는 것은 정상 종료
                // 경로 그대로이고, 다시 켜는 것은 떼어 놓은 셸이 한다. 보던 화면으로 돌아온다.
                Button("앱 재시작", systemImage: "arrow.clockwise") {
                    let section = controller.section.rawValue
                    dismiss()
                    DispatchQueue.main.async { AppRelauncher.relaunch(section: section) }
                }
                .buttonStyle(.bordered)
                .help("앱을 끄고 같은 번들을 다시 켭니다. 번들을 다시 만들었으면 새 코드로 뜹니다")
                Spacer()
                Button("종료", role: .destructive) { NSApplication.shared.terminate(nil) }
                    .buttonStyle(.borderless)
            }
        }
        .padding(Spacing.l)
        .frame(width: 380)
        .animation(.appControl, value: controller.phase)
        .animation(.appControl, value: controller.dictation.isRecording)
        .animation(.appControl, value: controller.audioRecorder.isRecording)
    }
}


struct MainWorkspaceView: View {
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @AppStorage("navigation.favorites") private var favorites = "overview,transcription,archive"
    @AppStorage("navigation.collapsed") private var collapsed = ""
    private var favoriteSections: [AppSection] { favorites.split(separator: ",").compactMap { AppSection(rawValue: String($0)) } }
    private func toggleFavorite(_ item: AppSection) {
        var values = favoriteSections
        if values.contains(item) { values.removeAll { $0 == item } } else { values.append(item) }
        favorites = values.map(\.rawValue).joined(separator: ",")
    }
    private func expanded(_ group: AppSection.Group) -> Binding<Bool> {
        Binding(get: { !collapsed.split(separator: "|").contains(Substring(group.rawValue)) }, set: { value in
            var groups = Set(collapsed.split(separator: "|").map(String.init))
            if value { groups.remove(group.rawValue) } else { groups.insert(group.rawValue) }
            collapsed = groups.sorted().joined(separator: "|")
        })
    }
    private func navigationRow(_ item: AppSection) -> some View {
        Button { controller.section = item } label: {
            Label(item.title, systemImage: item.symbol)
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .tag(item)
        .accessibilityIdentifier("sidebar.\(item.rawValue)")
        .contextMenu { Button(favoriteSections.contains(item) ? "즐겨찾기에서 제거" : "즐겨찾기에 추가") { toggleFavorite(item) } }
    }

    @ObservedObject var controller: AutomationController
    @ObservedObject private var appearance = AppearanceModel.shared

    var body: some View {
        NavigationSplitView {
            List(selection: Binding<AppSection?>(get: { controller.section }, set: { controller.section = $0 ?? .overview })) {
                Section("즐겨찾기") {
                    ForEach(favoriteSections) { item in navigationRow(item) }
                }
                ForEach(AppSection.Group.allCases.filter { $0 != .preferences && !$0.members.isEmpty }) { group in
                    Section(isExpanded: expanded(group)) {
                        ForEach(group.members) { item in navigationRow(item) }
                    } header: { Text(group.rawValue) }
                }
            }
            .listStyle(.sidebar)
            .safeAreaInset(edge: .top) {
                Button("화면 찾기", systemImage: "magnifyingglass") { controller.showsCommandPalette = true }
                    .buttonStyle(.plain).frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    .help("화면 이름이나 기능으로 찾습니다 (⌘K)")
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 260)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    Divider()
                    Button { controller.section = .settings } label: {
                        HStack {
                            Label("설정", systemImage: "gearshape")
                            Spacer()
                        }
                        .padding(10)
                        .background(controller.section == .settings ? Color.snuBlue.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("sidebar.settings")
                    .help("앱 환경 설정으로 이동")
                    .padding(8)
                }
                .background(Color(nsColor: .windowBackgroundColor))
            }
        } detail: {
            Group {
                switch controller.section {
                case .overview: OverviewView(controller: controller)
                case .documents: DocumentRecognitionView(controller: controller)
                case .scan: ScanCorrectionView(controller: controller)
                case .pdf: PDFEditorView(controller: controller)
                case .print: PrintView(controller: controller)
                case .transcription: TranscriptionView(controller: controller)
                case .audioCleanup: AudioCleanupView(controller: controller)
                case .cutout: CutoutView(controller: controller)
                case .upscale: UpscaleView(controller: controller)
                case .settings: SettingsWindow(controller: controller)
                case .compression: FileCompressionView(controller: controller)
                case .convert: FileConversionView(controller: controller)
                case .briefing: BriefingStatusWorkspaceView(controller: controller)
                case .archive: BriefingArchiveView(controller: controller)
                case .briefingCalendar: BriefingCalendarView(controller: controller)
                }
            }
            // Screens now carry their own name into the title bar, so switching
            // sections crossfades the body rather than swapping it instantly.
            .animation(.appContent, value: controller.section)
            // 어느 화면에서 나온 결과든 프린터로 넘길 수 있게 하는 한 줄. 결과 카드는
            // 자기 도구의 모델만 알고 컨트롤러를 모르므로, 길을 환경으로 내려 준다.
            .environment(\.sendToPrinter) { controller.sendToPrinter($0) }
            .environment(\.sendToTool) { controller.sendToTool($0, urls: $1) }
            .environment(\.navigateToSection) { controller.section = $0 }
        }
        .task {
            controller.openLaunchFiles()
        }
        .sheet(isPresented: $controller.showsCommandPalette) { CommandPalette(controller: controller) }
        .transaction { if reducesMotion { $0.disablesAnimations = true; $0.animation = nil } }
        .navigationSplitViewStyle(.balanced)
        // The window's minimum belongs to the window, not to whichever screen
        // happens to be showing. It used to be a `minWidth: 760` buried inside
        // 녹음·전사 alone, so picking that one tab raised the whole window's
        // minimum while every other tab had none at all.
        .frame(minWidth: 940, minHeight: 620)
        .tint(appearance.accent.color)
    }
}

struct OverviewView: View {
    @ObservedObject private var recorder: AudioRecorder
    @ObservedObject private var dictation: DictationController
    init(controller: AutomationController) {
        self.controller = controller
        self.recorder = controller.audioRecorder
        self.dictation = controller.dictation
    }

    @ObservedObject var controller: AutomationController
    @Environment(\.openSettings) private var openSettings

    private let columns = [GridItem(.adaptive(minimum: 210), spacing: Spacing.l)]

    var body: some View {
        WorkspaceScreen(title: AppSection.overview.title, subtitle: AppSection.overview.subtitle) {
            today
            if !controller.processingQueue.isEmpty { ProcessingQueueCard(controller: controller) }
            LocalWorkCard()
            runProblems
            LazyVGrid(columns: columns, spacing: Spacing.l) {
                StatusTile(
                    title: "자동 브리핑",
                    value: !controller.isRunning && !controller.briefingHealth.failures.isEmpty ? "일부 소스 실패" : controller.phase.rawValue,
                    // When it is not running, the useful number is not the
                    // collection range — that is a setting, and it never changes
                    // on its own. It is when this last worked.
                    detail: controller.isRunning ? controller.briefingETAString : controller.briefingHealth.summary(),
                    symbol: "tray.full",
                    isBusy: controller.isRunning,
                    isAlarming: !controller.isRunning && controller.briefingHealth.isStale()
                ) { controller.section = .briefing }

                StatusTile(
                    title: "녹음 보관함",
                    value: "\(controller.recordings.count)개",
                    detail: controller.recordings.first.map { controller.recordingOrganizer.displayTitle(for: $0) } ?? "아직 녹음이 없습니다",
                    symbol: "waveform",
                    isBusy: controller.isTranscribing || controller.audioRecorder.isRecording
                ) { controller.section = .transcription }

                StatusTile(
                    title: "받아쓰기 단축키",
                    value: controller.dictation.shortcut == .disabled ? "꺼짐" : controller.dictation.shortcut.title,
                    detail: controller.dictation.status,
                    symbol: controller.dictation.isRecording ? "mic.fill" : "mic",
                    isBusy: controller.dictation.isRecording || controller.dictation.isTranscribing
                ) {
                    controller.settingsTab = .dictation
                    openSettings()
                }

                PrintOverviewTile(model: controller.printing) { controller.section = .print }
            }

            overdue

            recentRecordings

            tools

            OverviewSection {
                HStack(spacing: Spacing.s) {
                    Button(controller.isRunning ? "브리핑 중지" : "인박스 정리 시작",
                           systemImage: controller.isRunning ? "stop.fill" : "tray.full.fill") {
                        controller.isRunning ? controller.stopBriefing() : controller.startBriefing()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(controller.isRunning ? .red : .snuBlue)
                    .help(controller.isRunning ? "실행을 중지합니다 (⌘.)" : "지금 수집하고 정리합니다 (⌘R)")

                    Button(controller.audioRecorder.isRecording ? "녹음 중지" : "녹음 시작",
                           systemImage: controller.audioRecorder.isRecording ? "stop.circle.fill" : "record.circle") {
                        controller.toggleRecording()
                        controller.section = .transcription
                    }
                    .buttonStyle(.bordered)
                    .tint(controller.audioRecorder.isRecording ? .red : .primary)
                    .help("녹음·전사 화면으로 이동하며 녹음을 시작합니다")

                    Button("화면 영역 캡처", systemImage: "camera.viewfinder") {
                        controller.section = .documents
                        controller.captureScreenAndRecognize()
                    }
                    .buttonStyle(.bordered)
                    .disabled(controller.isRecognizingDocument)
                    .help("화면 일부를 골라 바로 텍스트로 인식합니다")

                    Spacer()

                    if !controller.briefingArchive.days.isEmpty {
                        Button("최근 브리핑", systemImage: "checklist", action: controller.openLatestResult)
                            .buttonStyle(.link)
                            .font(.callout)
                            .help("가장 최근 브리핑을 보관함에서 엽니다 (⇧⌘B)")
                    }
                }
            } label: {
                Label("지금 할 수 있는 것", systemImage: "bolt").font(.headline)
            }
        }
        .animation(.appContent, value: controller.processingQueue.map(\.id))
        .animation(.appContent, value: controller.isRunning)
        .task {
            controller.todayEvents = CalendarSource().today()
            // Re-read rather than trust what was loaded at launch: a run started
            // from the menu bar, or the date rolling over, both change the answer.
            // The archive and this line share one decode of `state.json`, made off
            // the main thread — 개요 is the default screen and appears often.
            if let health = await controller.briefingArchive.reloadInBackground() {
                controller.briefingHealth = health
            }
        }
    }

    /// What the last run could not reach.
    ///
    /// This is the surface the sixteen-day Gmail outage needed and did not have.
    /// A source that failed is named here, on the first screen, until a run
    /// succeeds without it — not in a caption at the foot of another screen.
    @ViewBuilder
    private var runProblems: some View {
        let health = controller.briefingHealth
        if let error = health.lastError, !error.isEmpty {
            problemBox(symbol: "xmark.octagon.fill", tint: .red,
                       title: "\(health.when())의 실행이 실패했습니다", lines: [error])
        } else if !health.failures.isEmpty {
            // Dated, not just "마지막". A seventeen-day-old failure written as
            // "마지막 브리핑에서" reads as a problem happening now — and the one
            // this actually showed, a missing Slack token, had been fixed days
            // before. The reader has to be able to tell those apart.
            problemBox(symbol: "exclamationmark.triangle.fill", tint: .orange,
                       title: "\(health.when()) 브리핑에서 \(health.failures.count)건의 문제가 있었습니다",
                       lines: health.failures)
        }
    }

    private func problemBox(symbol: String, tint: Color, title: String, lines: [String]) -> some View {
        OverviewSection {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text("일부 소스를 읽지 못했습니다. 저장된 브리핑을 볼 수 있으며 연결 상태에서 원인과 복구 방법을 확인할 수 있습니다.")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(2)
                DisclosureGroup("오류 상세 \(lines.count)건") {
                    ForEach(lines, id: \.self) { line in
                        Text(line).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                HStack(spacing: Spacing.s) {
                    Button("연결 상태 점검", systemImage: "stethoscope") {
                        controller.settingsTab = .connections
                        openSettings()
                    }
                    .buttonStyle(.bordered)
                    Button("실패한 소스만 재시도", systemImage: "arrow.clockwise") { controller.startBriefing(retryFailedOnly: true) }
                        .buttonStyle(.bordered)
                        .disabled(controller.isRunning)
                    Spacer()
                }
                .padding(.top, Spacing.xs)
            }
        } label: {
            Label(title, systemImage: symbol).font(.headline).foregroundStyle(tint)
        }
        .transition(.appCard)
    }

    /// What is actually happening today: the Mac's own calendar, and whatever
    /// the briefing says is due before the day is out.
    ///
    /// Both halves are already on this machine — the calendar is read for the
    /// briefing anyway and the deadlines are in the archive — so this costs one
    /// EventKit query and no network at all. It stays hidden on a day with
    /// nothing in it rather than showing an empty box.
    ///
    /// Deadlines that have already passed are *not* here; they have their own
    /// heading below. A box called 오늘 that fills up with a fortnight-old
    /// deadline and never empties stops being read.
    @ViewBuilder
    private var today: some View {
        let due = controller.briefingArchive.dueToday()
        if !controller.todayEvents.isEmpty || !due.isEmpty {
            OverviewSection {
                VStack(spacing: 0) {
                    ForEach(Array(controller.todayEvents.enumerated()), id: \.element.id) { index, event in
                        if index > 0 { Divider() }
                        row(symbol: "calendar", tint: .snuBlueLabel, lead: event.timeText, title: event.title, trailing: event.calendarTitle) {
                            NSWorkspace.shared.open(URL(string: "ical://")!)
                        }
                    }
                    ForEach(Array(due.prefix(BriefingArchiveModel.dueTodayLimit).enumerated()), id: \.element.id) { index, entry in
                        if index > 0 || !controller.todayEvents.isEmpty { Divider() }
                        row(
                            symbol: entry.isOverdue() ? "exclamationmark.triangle.fill" : "circle.badge.exclamationmark",
                            tint: entry.isOverdue() ? .red : .orange,
                            // A two-week-old deadline under a heading that says
                            // 오늘 reads as a bug unless it says it is late.
                            lead: entry.isOverdue() ? "지남 · \(entry.deadlineText ?? "")" : (entry.deadlineText ?? "오늘"),
                            title: entry.title,
                            trailing: entry.source
                        ) {
                            controller.briefingArchive.selectedDateKey = entry.dateKey
                            controller.section = .archive
                        }
                    }
                }
            } label: {
                HStack(spacing: Spacing.s) {
                    Label("오늘", systemImage: "calendar.day.timeline.left").font(.headline)
                    if !due.isEmpty {
                        Text("마감 \(due.count)개")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                }
            }
            .transition(.appCard)
        }
    }

    /// Deadlines already gone. Separated from 오늘 on purpose and capped
    /// separately, so a backlog cannot squeeze out the day's actual work; the
    /// full list is in the archive.
    @ViewBuilder
    private var overdue: some View {
        let late = controller.briefingArchive.overdue()
        if !late.isEmpty {
            OverviewSection {
                VStack(spacing: 0) {
                    ForEach(Array(late.prefix(BriefingArchiveModel.overdueLimit).enumerated()), id: \.element.id) { index, entry in
                        if index > 0 { Divider() }
                        row(
                            symbol: "exclamationmark.triangle.fill", tint: .red,
                            lead: "지남 · \(entry.deadlineText ?? "")",
                            title: entry.title, trailing: entry.source
                        ) {
                            controller.briefingArchive.selectedDateKey = entry.dateKey
                            controller.section = .archive
                        }
                    }
                    if late.count > BriefingArchiveModel.overdueLimit {
                        Divider()
                        Button("보관함에서 \(late.count)개 모두 보기") { controller.section = .archive }
                            .buttonStyle(.link)
                            .font(.callout)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, Spacing.s)
                    }
                }
            } label: {
                HStack(spacing: Spacing.s) {
                    Label("밀린 것", systemImage: "clock.badge.exclamationmark").font(.headline)
                    Text("\(late.count)개")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.red)
                }
            }
            .transition(.appCard)
        }
    }

    private func row(symbol: String, tint: Color, lead: String, title: String, trailing: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Spacing.m) {
                Image(systemName: symbol).foregroundStyle(tint).frame(width: 16)
                Text(lead)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .frame(width: 150, alignment: .leading)
                Text(title).font(.callout).lineLimit(1)
                Spacer(minLength: Spacing.s)
                Text(trailing).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
            }
            .padding(.vertical, 6)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    /// Every file tool, with a few words about what it is for.
    ///
    /// The sidebar lists the same names, but nine of them is past what anyone
    /// holds in their head, and the sidebar has no room to say what any of them
    /// does. This is the screen where the answer to "어디서 하지?" lives.
    ///
    /// 자동 브리핑 and 브리핑 보관함 are deliberately not here. They already have
    /// a status tile at the top of this screen and a button in 지금 할 수 있는 것,
    /// so a third copy was duplication for its own sake.
    private var tools: some View {
        OverviewSection {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 215), spacing: Spacing.m)], spacing: Spacing.m) {
                ForEach(AppSection.allCases.filter { $0 != .overview && $0 != .briefing && $0 != .archive && $0 != .briefingCalendar }) { section in
                    ToolShortcut(section: section) { controller.section = section }
                }
            }
            .padding(.top, Spacing.xs)
        } label: {
            Label("도구", systemImage: "square.grid.2x2").font(.headline)
        }
    }

    /// The five most recent takes, so the first screen is a place to resume work
    /// rather than a place to read three numbers and leave.
    @ViewBuilder
    private var recentRecordings: some View {
        if !controller.recordings.isEmpty {
            OverviewSection {
                VStack(spacing: 0) {
                    ForEach(Array(controller.recordings.prefix(5).enumerated()), id: \.element.id) { index, recording in
                        if index > 0 { Divider() }
                        Button {
                            controller.selectRecording(recording)
                            controller.section = .transcription
                        } label: {
                            HStack(spacing: Spacing.m) {
                                Image(systemName: recording.source == .app ? "mic.fill" : "waveform")
                                    .foregroundStyle(Color.snuBlueLabel)
                                    .frame(width: 18)
                                Text(controller.recordingOrganizer.displayTitle(for: recording)).lineLimit(1)
                                ForEach(controller.recordingOrganizer.tags(for: recording.id).prefix(2), id: \.self) { tag in
                                    Text(tag)
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 6).padding(.vertical, 1)
                                        .background(Color.snuBlue.opacity(0.16), in: Capsule())
                                }
                                Spacer(minLength: Spacing.s)
                                let runs = controller.transcriptRuns(for: recording).count
                                if runs > 0 {
                                    Label("\(runs)", systemImage: "doc.on.doc.fill")
                                        .font(.caption)
                                        .foregroundStyle(.green)
                                        .help("전사본 \(runs)개")
                                }
                                Text(recording.date.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, Spacing.s)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("녹음·전사에서 이 녹음을 엽니다")
                    }
                }
            } label: {
                Label("최근 녹음", systemImage: "clock.arrow.circlepath").font(.headline)
            }
        }
    }
}

/// Keep section headings as ordinary children instead of GroupBox title-element
/// references, so accessibility consumers can traverse a stable hierarchy.
struct OverviewSection<Content: View, Heading: View>: View {
    @ViewBuilder let content: () -> Content
    @ViewBuilder let label: () -> Heading

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            label()
                .accessibilityElement(children: .combine)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Spacing.l)
        .contentCard()
        .accessibilityElement(children: .contain)
    }
}

/// One tool on the 개요 launcher: its symbol, its name, and what it is for.
struct ToolShortcut: View {
    let section: AppSection
    let open: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: Spacing.m) {
                Image(systemName: section.symbol)
                    .font(.title3)
                    .foregroundStyle(Color.snuBlueLabel)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 1) {
                    Text(section.title).font(.callout.weight(.medium))
                    Text(section.hint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 0)
            }
            .padding(Spacing.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .scaleEffect(isHovering ? 1.015 : 1)
        .animation(.appControl, value: isHovering)
        .help(section.subtitle)
        .accessibilityLabel("\(section.title) 화면으로 이동")
    }
}

/// A tile that is also the way into the screen it summarises. Fixed 180-point
/// tiles used to sit in a row that could not reflow, and clicking one did
/// nothing.
struct StatusTile: View {
    let title: String
    let value: String
    var detail: String = ""
    let symbol: String
    var isBusy = false
    /// Draws attention to the tile's own detail line. Used when the number on it
    /// is the problem — a briefing that has not succeeded in days.
    var isAlarming = false
    let open: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: Spacing.s) {
                HStack {
                    Image(systemName: symbol)
                        .font(.title2)
                        .foregroundStyle(isAlarming ? Color.orange : Color.snuBlueLabel)
                    Spacer()
                    if isBusy { ProgressView().controlSize(.small) }
                }
                Text(title).font(.caption).foregroundStyle(.secondary)
                Text(value).font(.title3.weight(.semibold)).lineLimit(1)
                if !detail.isEmpty {
                    Label {
                        Text(detail)
                    } icon: {
                        if isAlarming { Image(systemName: "exclamationmark.triangle.fill") }
                    }
                    .font(.caption2)
                    .foregroundStyle(isAlarming ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.tertiary))
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 84, alignment: .leading)
            .padding(Spacing.l)
            .glassPanel()
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .scaleEffect(isHovering ? 1.015 : 1)
        .animation(.appControl, value: isHovering)
        .accessibilityLabel("\(title), \(value)")
        .accessibilityHint("열려면 클릭하세요")
    }
}


struct BriefingStatusWorkspaceView: View {
    @ObservedObject var controller: AutomationController
    @Environment(\.openSettings) private var openSettings

    private var isDone: Bool { controller.phase == .completed }

    /// 자동 실행이 켜져 있으면 **왜 지금 돌지 않는지**를 적는다.
    ///
    /// 자동화는 안 돌았을 때 이유를 말해 주지 않으면 고장과 구별되지 않는다. 아침에
    /// 사람이 던지는 질문은 "어젯밤에 돌았나"이고, 답이 "아니오"라면 곧바로 "왜"가
    /// 따라온다. 꺼져 있을 때는 아무것도 그리지 않는다 — 쓰지 않는 기능이 자리를
    /// 차지할 이유가 없다.
    @ViewBuilder
    private var autoRun: some View {
        if controller.autoBriefingEnabled {
            HStack(alignment: .top, spacing: Spacing.s) {
                Image(systemName: "moon.zzz")
                    .foregroundStyle(Color.snuBlueLabel)
                VStack(alignment: .leading, spacing: 1) {
                    Text("밤 자동 실행 켜짐 · \(controller.autoBriefingStartHour)시–\((controller.autoBriefingStartHour + AutomationController.autoBriefingWindowHours) % 24)시")
                        .font(.callout.weight(.medium))
                    Text(controller.autoBriefingStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button("예약 설정") {
                    controller.settingsTab = .briefing
                    openSettings()
                }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
            }
            .padding(.horizontal, Spacing.l)
            .padding(.vertical, Spacing.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassPanel(Radius.card)
            .transition(.appCard)
        }
    }

    var body: some View {
        WorkspaceScreen(title: AppSection.briefing.title, subtitle: AppSection.briefing.subtitle) {
            progressPanel
            if let error = controller.errorMessage {
                DismissibleError(message: error) { controller.errorMessage = nil }
            }
            autoRun
            conditions
        }
        .animation(.appContent, value: controller.phase)
        .animation(.appContent, value: controller.errorMessage)
        .animation(.appContent, value: controller.autoBriefingEnabled)
        .toolbar {
            ToolbarItem {
                Button("보관함 열기", systemImage: "checklist", action: controller.openLatestResult)
                    .disabled(controller.briefingArchive.days.isEmpty)
                    .help("정리된 결과를 브리핑 보관함에서 봅니다 (⇧⌘B)")
            }
            ToolbarSpacer(.flexible)
            ToolbarItem {
                if controller.isRunning {
                    Button("중지", systemImage: "stop.fill") { controller.stopBriefing() }
                        .tint(.red)
                        .toolbarKeepsTitle()
                        .help("모델을 안전하게 해제하고 멈춥니다 (⌘.)")
                } else {
                    Button("인박스 정리 시작", systemImage: "tray.full.fill") { controller.startBriefing() }
                        .buttonStyle(.glassProminent)
                        .tint(.snuBlue)
                        .toolbarKeepsTitle()
                        .help("지금 수집하고 분류해 보관함에 저장합니다 (⌘R)")
                }
            }
        }
    }

    /// The run's conditions, and — new — when it last worked.
    ///
    /// This screen's own subtitle promises "수집부터 저장까지의 상태", and it used
    /// to show two settings and a progress bar: nothing about whether any source
    /// could be reached, and nothing about when a run last succeeded.
    private var conditions: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(spacing: Spacing.s) {
                Label(controller.selectedRange.rawValue, systemImage: "calendar.badge.clock")
                    .font(.callout)
                Text("·").foregroundStyle(.tertiary)
                Text(controller.briefingQualityMode.title)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("설정에서 변경") {
                    controller.settingsTab = .briefing
                    openSettings()
                }
                .buttonStyle(.link)
                .font(.caption)
                .help("수집 범위와 분석 품질을 바꿉니다 (⌘,)")
            }
            Divider()
            HStack(spacing: Spacing.s) {
                let stale = controller.briefingHealth.isStale()
                Image(systemName: stale ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(stale ? Color.orange : Color.green)
                    .font(.caption)
                Text(controller.briefingHealth.summary())
                    .font(.callout)
                    .foregroundStyle(stale ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                Spacer()
                Button("연결 상태 점검") {
                    controller.settingsTab = .connections
                    openSettings()
                }
                .buttonStyle(.link)
                .font(.caption)
                .help("각 소스에 실제로 닿는지 지금 확인합니다")
            }
        }
        .padding(.horizontal, Spacing.l)
        .padding(.vertical, Spacing.m)
        .glassPanel(Radius.card)
    }

    private var progressPanel: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack {
                Label(controller.phase.rawValue, systemImage: controller.isRunning ? "arrow.triangle.2.circlepath" : (isDone ? "checkmark.circle.fill" : "circle.dashed"))
                    .font(.headline)
                    .foregroundStyle(isDone ? Color.green : Color.snuBlueLabel)
                    .symbolEffect(.rotate, options: .repeating, isActive: controller.isRunning)
                Spacer()
            }
            ProgressView(value: controller.progressValue).tint(.snuBlue)
            if !controller.briefingETAString.isEmpty {
                Label(controller.briefingETAString, systemImage: "clock.arrow.circlepath")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .transition(.appBanner)
            }
            VStack(alignment: .leading, spacing: Spacing.s) {
                BriefingStatusRow(title: "새 항목 수집", active: controller.phase == .collecting, done: controller.phase == .classifying || controller.phase == .writing || isDone)
                BriefingStatusRow(title: "로컬 모델 분류", active: controller.phase == .classifying, done: controller.phase == .writing || isDone)
                BriefingStatusRow(title: "보관함에 저장", active: controller.phase == .writing, done: isDone)
                BriefingStatusRow(title: "모델 메모리 해제", active: false, done: isDone)
            }
            Text(controller.detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Spacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassPanel()
    }
}


struct BriefingStatusRow: View {
    let title: String
    let active: Bool
    let done: Bool

    var body: some View {
        HStack(spacing: Spacing.s) {
            Image(systemName: done ? "checkmark.circle.fill" : (active ? "circle.inset.filled" : "circle"))
                .foregroundStyle(done ? .green : (active ? Color.snuBlueLabel : .secondary))
                .symbolEffect(.pulse, options: .repeating, isActive: active)
            Text(title)
                .font(.callout)
                .foregroundStyle(active ? .primary : .secondary)
            Spacer()
        }
        .animation(.appControl, value: done)
        .animation(.appControl, value: active)
    }
}

/// Which pane ⌘, opens on, so a button elsewhere can send the reader somewhere
/// specific rather than to wherever they were last.

struct CommandPalette: View {
    @ObservedObject var controller: AutomationController
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selection: AppSection? = .overview
    @FocusState private var searchFocused: Bool
    private var results: [AppSection] { AppSection.matching(query) }
    var body: some View {
        VStack(spacing: 0) {
            TextField("화면 또는 기능 찾기", text: $query)
                .textFieldStyle(.roundedBorder).padding()
                .focused($searchFocused)
                .accessibilityIdentifier("navigation.search")
                .onKeyPress(.downArrow) { moveSelection(by: 1); return .handled }
                .onKeyPress(.upArrow) { moveSelection(by: -1); return .handled }
                .onSubmit { openSelection() }
            if results.isEmpty {
                ContentUnavailableView("검색 결과가 없습니다", systemImage: "magnifyingglass",
                                       description: Text("다른 화면 이름이나 기능으로 검색해 주세요."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("navigation.noResults")
            } else {
                ScrollViewReader { proxy in
                    List(selection: $selection) {
                        ForEach(results) { item in
                            Button { open(item) } label: {
                                VStack(alignment: .leading, spacing: Spacing.xs) {
                                    HStack { Label(item.title, systemImage: item.symbol); Spacer(); Text(item.shortcutLabel).foregroundStyle(.secondary) }
                                    Text(item.hint).font(.caption).foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .tag(item)
                            .id(item)
                        }
                    }
                    .accessibilityIdentifier("navigation.results")
                    .onChange(of: selection) { _, value in
                        if let value { proxy.scrollTo(value) }
                    }
                    .onKeyPress(.return) { openSelection(); return .handled }
                }
            }
            HStack {
                Text("↑↓ 선택 · Return 열기 · Esc 닫기").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding()
        }.frame(width: 480, height: 480)
        .onAppear { searchFocused = true }
        .onChange(of: query) { selection = results.first }
    }
    private func moveSelection(by offset: Int) {
        guard !results.isEmpty else { selection = nil; return }
        let current = selection.flatMap { results.firstIndex(of: $0) } ?? (offset > 0 ? -1 : results.count)
        selection = results[max(0, min(results.count - 1, current + offset))]
    }
    private func openSelection() {
        guard let selected = selection, results.contains(selected) else { return }
        open(selected)
    }
    private func open(_ section: AppSection) { controller.section = section; dismiss() }
}

struct LocalWorkCard: View {
    @State private var active: String?
    @State private var waiting: [String] = []
    var body: some View {
        Group {
            if let active {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("로컬 AI · " + active).font(.callout)
                    Spacer()
                    if !waiting.isEmpty { Text("대기 \(waiting.count)개 · " + waiting.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary) }
                }.padding(12).glassPanel()
            }
        }.task {
            for await snapshot in await LocalModelCoordinator.shared.updates() {
                active = snapshot.active; waiting = snapshot.waiting
            }
        }
    }
}

extension OverviewSection where Heading == Text {
    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.content = content; self.label = { Text(title).font(.headline) }
    }
}
extension OverviewSection where Heading == EmptyView {
    init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content; self.label = { EmptyView() }
    }
}
