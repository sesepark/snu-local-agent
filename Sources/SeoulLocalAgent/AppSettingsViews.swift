import SwiftUI
import AppKit
import PhotosUI
import UniformTypeIdentifiers
import AVFoundation
import Combine

enum SettingsTab: String, Hashable, CaseIterable {
    case briefing, connections, classification, transcription, dictation, tools, printer, appearance, storage

    var title: String {
        switch self {
        case .storage: "저장 공간·복구"
        case .appearance: "모양"
        case .briefing: "브리핑"
        case .connections: "연결 상태"
        case .classification: "분류 기준"
        case .transcription: "전사 / AI 요약"
        case .dictation: "받아쓰기"
        case .tools: "도구"
        case .printer: "프린터"
        }
    }
    var symbol: String {
        switch self {
        case .storage: "internaldrive"
        case .appearance: "paintpalette"
        case .briefing: "tray.full"
        case .connections: "stethoscope"
        case .classification: "line.3.horizontal.decrease.circle"
        case .transcription: "waveform"
        case .dictation: "mic"
        case .tools: "wand.and.stars"
        case .printer: "printer"
        }
    }
}

/// The ⌘, window. These nine sections used to be one `Form` inside a sidebar
/// row, with six `TextEditor`s in a single scroll that ran several screens long.
/// Splitting them by subject is the difference between finding a setting and
/// hunting for it.
struct SettingsWindow: View {
    @State private var settingsSearch = ""
    @ObservedObject var controller: AutomationController
    @ObservedObject private var appearance = AppearanceModel.shared

    var body: some View {
        // Bound, not free: a button that says 연결 상태 점검 has to land on that
        // tab. `openSettings()` alone reopens whichever tab was left showing, so
        // the promise the button makes was one it could not keep.
        NavigationSplitView {
            List(SettingsTab.allCases.filter { settingsSearch.isEmpty || $0.title.localizedCaseInsensitiveContains(settingsSearch) }, id: \.self, selection: $controller.settingsTab) { tab in
                Label {
                    Text(tab.title)
                } icon: {
                    Image(systemName: tab.symbol).foregroundStyle(appearance.accent.label)
                }
                .tag(tab)
            }
            .searchable(text: $settingsSearch, prompt: "설정 찾기")
            .safeAreaInset(edge: .bottom) { Text(BuildIdentity.summary).font(.caption2).foregroundStyle(.secondary).padding(8).textSelection(.enabled) }
            .navigationSplitViewColumnWidth(min: 170, ideal: 185, max: 220)
        } detail: {
            Group {
                switch controller.settingsTab {
                case .storage: StorageSettingsView(controller: controller)
                case .appearance: AppearanceSettingsView()
                case .briefing: BriefingSettingsTab(controller: controller)
                case .connections: ConnectionSettingsTab(controller: controller, model: controller.connectionHealth)
                case .classification: ClassificationSettingsTab(controller: controller)
                case .transcription: TranscriptionSettingsTab(controller: controller)
                case .dictation: Form { DictationSettingsSection(dictation: controller.dictation) }.formStyle(.grouped)
                case .tools: ToolSettingsTab(controller: controller)
                case .printer: PrintSettingsTab(model: controller.printing)
                }
            }.navigationTitle(controller.settingsTab.title)
        }
        .frame(minWidth: 780, idealWidth: 850, minHeight: 580, idealHeight: 640)
        .tint(appearance.accent.color)
    }
}

struct BriefingSettingsTab: View {
    @ObservedObject var controller: AutomationController
    @AppStorage("slackMentionUserID") private var slackMentionUserID = ""
    @State private var webNoticeSites = WebNoticeConfiguration.load()
    @State private var webNoticeConfigurationIssue = WebNoticeConfiguration.loadIssue()
    @State private var showsWebNoticeEditor = false

    var body: some View {
        Form {
            Section("수집") {
                Picker("수집 범위", selection: $controller.selectedRange) {
                    ForEach(CollectionRange.allCases) { Text($0.rawValue).tag($0) }
                }
                Picker("분석 품질", selection: $controller.briefingQualityMode) {
                    ForEach(BriefingQualityMode.allCases) { Text($0.title).tag($0) }
                }
                Text(controller.briefingQualityMode.explanation).font(.caption).foregroundStyle(.secondary)
                Stepper("TODO 최대 \(controller.briefingMaxActions)개", value: $controller.briefingMaxActions, in: 3...20)
                Stepper("확인 항목 최대 \(controller.briefingMaxReferences)개", value: $controller.briefingMaxReferences, in: 3...20)
                TextField("내 Slack Member ID (채널 멘션용)", text: $slackMentionUserID)
                Text("Slack DM은 Member ID 없이 수집하며, 채널은 이 ID의 멘션만 수집합니다. `마지막 성공 이후`는 직전 실행이 수동 재검토였어도 그 시점부터 이어서 수집하고, 기록이 없으면 최대 30일까지 거슬러 봅니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            LocalModelSettingsSection()
            Section("밤에 스스로 실행") {
                // 확인은 체크박스 하나. 위험한 동작이 아니고, 끄는 것도 같은 한 번이다.
                Toggle("조건이 맞으면 밤에 한 번 자동으로 정리", isOn: $controller.autoBriefingEnabled)
                Picker("시작 시각", selection: $controller.autoBriefingStartHour) {
                    ForEach([0, 1, 2, 3, 4], id: \.self) { hour in
                        Text("\(hour)시–\((hour + AutomationController.autoBriefingWindowHours) % 24)시").tag(hour)
                    }
                }
                .disabled(!controller.autoBriefingEnabled)
                Text("**전원이 꽂혀 있고, 노트북이 열려 있고, \(Int(BriefingAutopilot.idleThreshold) / 60)분 넘게 아무것도 누르지 않았고, 다른 작업이 돌고 있지 않을 때** 하루 한 번 실행합니다. 도는 동안에는 이 Mac이 유휴로 잠들지 않게 잡아 두고 끝나면 놓습니다.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("**노트북을 닫으면 이 Mac은 잠들고, 잠든 동안에는 돌지 않습니다.** 뚜껑을 닫아 둔 밤에도 돌게 하려면 예약 기상(`pmset repeat`)이나 launch agent가 필요하고, 둘 다 이 앱이 설치하지 않습니다. 로그인·화면 열기·잠자기 해제로 시작하는 일은 여전히 없습니다.")
                    .font(.caption).foregroundStyle(.secondary)
                if controller.autoBriefingEnabled {
                    LabeledContent("지금 상태", value: controller.autoBriefingStatus)
                        .font(.caption)
                }
            }
            Section("무엇을 읽는가") {
                // These rows say what each source is *for*. What each source can
                // actually reach right now is a live question with a live answer,
                // and it belongs in 연결 상태 — printing a fixed "읽기 전용" here
                // and calling it a status is exactly what hid a dead Gmail token
                // for sixteen days.
                IntegrationStatusRow(symbol: "envelope", title: "Gmail", detail: "설정한 계정의 새 메일 · 읽기 전용", status: "")
                IntegrationStatusRow(symbol: "bubble.left.and.bubble.right", title: "Slack", detail: "DM 및 내 멘션 · 읽기 전용", status: "")
                IntegrationStatusRow(symbol: "message", title: "메시지", detail: "iMessage · SMS · RCS 수신 · 읽기 전용", status: "")
                IntegrationStatusRow(
                    symbol: "globe",
                    title: "웹 공지",
                    detail: "학교 공지 게시판 \(webNoticeSites.filter(\.enabled).count)곳 · 공개 페이지만 읽음",
                    status: ""
                ) {
                    Button("목록 관리") { showsWebNoticeEditor = true }
                    .buttonStyle(.borderless)
                    .help("앱 안에서 웹 공지 게시판을 추가하거나 끕니다")
                }
                if let webNoticeConfigurationIssue {
                    Text(webNoticeConfigurationIssue).font(.caption).foregroundStyle(.red)
                }
                IntegrationStatusRow(
                    symbol: "graduationcap",
                    title: "eTL",
                    detail: "이번 학기 과목의 공지 · 과제 마감 · 미제출 · 쪽지 · 수업 일정 · 읽기 전용",
                    status: ""
                ) {
                    Button("토큰 넣기") {
                        // 토큰은 화면에서 받지 않는다. 값이 셸 기록에도 남지 않는 명령을
                        // 복사해 주고, 실제로 넣는 일은 연결 상태 탭이 안내한다.
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(ETLConfiguration.tokenCommand, forType: .string)
                    }
                    .buttonStyle(.borderless)
                    .help("Keychain에 토큰을 넣는 명령을 복사합니다. 붙여 넣고 실행하면 토큰을 화면에 보이지 않게 입력받습니다.")
                }
                IntegrationStatusRow(symbol: "calendar", title: "캘린더 · 미리 알림", detail: "앞으로 14일 일정 읽기 · 전용 캘린더와 목록에만 쓰기", status: "")
                Text("캘린더 일정은 인박스 정리에 일정 맥락으로 포함됩니다. 앱이 만드는 일정과 미리 알림은 전부 '\(AgentCalendar.title)' 이름의 전용 캘린더·목록에만 들어가며, 원래 쓰던 캘린더의 일정은 만들거나 고치거나 지우지 않습니다. 지금 각 소스에 실제로 닿는지는 **연결 상태** 탭에서 점검합니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            webNoticeSites = WebNoticeConfiguration.load()
            webNoticeConfigurationIssue = WebNoticeConfiguration.loadIssue()
        }
        .sheet(isPresented: $showsWebNoticeEditor) {
            WebNoticeSettingsSheet(sites: webNoticeSites) { saved in
                webNoticeSites = saved
            }
        }
    }
}

/// The public-board list used by automatic briefings. It used to be reachable
/// only as a JSON file in Finder, which made adding one require knowing the file
/// shape and hand-writing an encoded URL. This sheet keeps that file as the
/// storage format while making the ordinary path entirely in-app.
struct WebNoticeSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var sites: [WebNoticeSite]
    @State private var showsAddSite = false
    @State private var errorMessage: String?
    let onSave: ([WebNoticeSite]) -> Void

    init(sites: [WebNoticeSite], onSave: @escaping ([WebNoticeSite]) -> Void) {
        _sites = State(initialValue: sites)
        self.onSave = onSave
    }

    private var builtInIDs: Set<String> { Set(WebNoticeCatalog.defaults.map(\.id)) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach($sites) { $site in
                        HStack(alignment: .top, spacing: Spacing.m) {
                            Toggle("", isOn: $site.enabled)
                                .labelsHidden()
                                .help(site.enabled ? "이 게시판을 브리핑에서 제외" : "이 게시판을 브리핑에 포함")
                            VStack(alignment: .leading, spacing: Spacing.xs) {
                                Text(site.name)
                                Text(site.url.absoluteString.removingPercentEncoding ?? site.url.absoluteString)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Text(site.interest == .direct ? "모든 새 공지" : "지원 가능한 프로그램 위주")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            Spacer(minLength: Spacing.s)
                            if !builtInIDs.contains(site.id) {
                                Button(role: .destructive) {
                                    sites.removeAll { $0.id == site.id }
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                                .help("이 게시판 삭제")
                            }
                        }
                        .padding(.vertical, Spacing.xs)
                    }
                } header: {
                    Text("\(sites.filter(\.enabled).count)곳 사용 중")
                } footer: {
                    Text("새 게시판은 다음 브리핑에서 현재 목록을 기준선으로 저장하고, 그다음 실행부터 새 글만 보고합니다. 기본 게시판은 끌 수 있고, 직접 추가한 게시판은 삭제할 수 있습니다.")
                }
            }
            .navigationTitle("웹 공지 목록")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("취소") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showsAddSite = true
                    } label: {
                        Label("게시판 추가", systemImage: "plus")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("저장") { save() }
                }
            }
        }
        .frame(width: 660, height: 520)
        .sheet(isPresented: $showsAddSite) {
            AddWebNoticeSiteSheet(existingIDs: Set(sites.map(\.id))) { site in
                sites.append(site)
            }
        }
        .alert("웹 공지 목록을 저장하지 못했습니다", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "알 수 없는 오류입니다.")
        }
    }

    private func save() {
        do {
            try WebNoticeConfiguration.save(sites)
            onSave(sites)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct AddWebNoticeSiteSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var pageAddress = ""
    @State private var feedAddress = ""
    @State private var interest: WebNoticeInterest = .direct
    @State private var errorMessage: String?
    let existingIDs: Set<String>
    let onAdd: (WebNoticeSite) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("게시판") {
                    TextField("이름", text: $name, prompt: Text("예: 전기·정보공학부"))
                    TextField("목록 페이지 주소", text: $pageAddress, prompt: Text("https://example.edu/notices"))
                    TextField("RSS 또는 Atom 주소 (선택)", text: $feedAddress, prompt: Text("https://example.edu/feed"))
                    Text("RSS/Atom 주소가 있으면 더 빠르고 안정적으로 읽고, 없으면 목록 페이지에서 공지 링크를 찾습니다.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("포함할 공지") {
                    Picker("대상", selection: $interest) {
                        Text("모든 새 공지").tag(WebNoticeInterest.direct)
                        Text("지원 가능한 프로그램 위주").tag(WebNoticeInterest.programsOnly)
                    }
                    Text(interest == .direct
                         ? "내 소속 게시판이나 학교 전체 기관처럼 모든 글을 분류 모델에 보냅니다."
                         : "다른 단과대 게시판처럼 내부 행정 공지는 줄이고, 모집·신청·장학 등 참여할 수 있는 글을 중심으로 보냅니다.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let errorMessage {
                    Section { Text(errorMessage).foregroundStyle(.red) }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("웹 게시판 추가")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("취소") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("추가") { add() }
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  || pageAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .frame(width: 520, height: 390)
    }

    private func add() {
        do {
            let site = try WebNoticeConfiguration.site(
                name: name,
                pageAddress: pageAddress,
                feedAddress: feedAddress,
                interest: interest
            )
            guard !existingIDs.contains(site.id) else {
                throw WebNoticeConfigurationError.duplicateAddress
            }
            onAdd(site)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// 설정 › 연결 상태.
///
/// Every row here performs the read the briefing performs and reports what came
/// back, because the pane this replaces printed fixed strings. The check is
/// manual: it spawns `gog` per account and fetches fifteen notice boards, and
/// neither should happen merely because a settings window was opened.
struct ConnectionSettingsTab: View {
    @ObservedObject var controller: AutomationController
    @ObservedObject var model: ConnectionHealthModel

    var body: some View {
        Form {
            Section {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                    Image(systemName: model.briefing.isStale() ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(model.briefing.isStale() ? Color.orange : Color.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.briefing.summary()).font(.callout.weight(.medium))
                        if let error = model.briefing.lastError, !error.isEmpty {
                            Text("마지막 오류: \(error)").font(.caption).foregroundStyle(.red)
                        } else if !model.briefing.failures.isEmpty {
                            Text(model.briefing.failures.joined(separator: "\n"))
                                .font(.caption).foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer()
                }
            } header: {
                Text("마지막 인박스 정리")
            }

            Section {
                ForEach(model.checks) { check in
                    ConnectionCheckRow(check: check) { remedy in apply(remedy) }
                }
            } header: {
                HStack {
                    Text("소스")
                    Spacer()
                    if let checkedAt = model.lastCheckedAt {
                        Text("점검 \(checkedAt.formatted(date: .omitted, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text("점검은 각 소스에 실제로 한 번씩 읽기를 시도합니다. Gmail은 계정마다 `gog`를 한 번 실행하고, 웹 공지는 등록한 게시판을 모두 받아 봅니다. 여기서 보내는 것은 없습니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                HStack(spacing: Spacing.s) {
                    Button(model.isChecking ? "점검 중…" : "지금 점검", systemImage: "stethoscope") { model.check() }
                        .buttonStyle(.borderedProminent).tint(.snuBlue)
                        .disabled(model.isChecking)
                    if model.isChecking {
                        ProgressView().controlSize(.small)
                        Button("중지") { model.cancel() }.buttonStyle(.bordered)
                    }
                    Spacer()
                    if !model.status.isEmpty {
                        Text(model.status).font(.caption).foregroundStyle(.secondary)
                    } else if !model.isChecking, model.lastCheckedAt != nil {
                        Text(model.problemCount == 0 ? "모든 소스 정상" : "문제 \(model.problemCount)건")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(model.problemCount == 0 ? .green : .orange)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .animation(.appContent, value: model.checks.map(\.state.rawValue))
        .onAppear { model.checkOnPaneEntry() }
    }

    private func apply(_ remedy: ConnectionCheck.Remedy) {
        switch remedy {
        case .openPrivacySettings(let url):
            if let target = URL(string: url) { NSWorkspace.shared.open(target) }
        case .revealFile(let url):
            // Reveal rather than open: the parent folder is what the user needs
            // when the file does not exist yet.
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case .copyCommand(let command):
            ArchiveClipboard.put(command)
            model.status = "터미널에 붙여넣어 실행해 주세요."
        case .requestCalendarAccess:
            controller.requestCalendarAccess()
            Task { try? await Task.sleep(for: .seconds(1)); model.refreshPermissions() }
        case .requestReminderAccess:
            controller.requestReminderAccess()
            Task { try? await Task.sleep(for: .seconds(1)); model.refreshPermissions() }
        }
    }
}

struct ConnectionCheckRow: View {
    let check: ConnectionCheck
    let apply: (ConnectionCheck.Remedy) -> Void

    private var tint: Color {
        switch check.state {
        case .checking: .secondary
        case .ok: .green
        case .warning: .orange
        case .failed: .red
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.m) {
            Image(systemName: check.state.symbol)
                .foregroundStyle(tint)
                .frame(width: 18)
                .symbolEffect(.pulse, options: .repeating, isActive: check.state == .checking)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: Spacing.xs) {
                    Image(systemName: check.symbol).foregroundStyle(.secondary).font(.caption)
                    Text(check.title).font(.callout.weight(.medium))
                }
                Text(check.summary)
                    .font(.caption)
                    .foregroundStyle(check.state == .ok ? AnyShapeStyle(.secondary) : AnyShapeStyle(tint))
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = check.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: Spacing.s)
            if let remedy = check.remedy, check.state != .ok || remedy.isAlwaysOffered {
                Button(remedy.title) { apply(remedy) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 2)
    }
}

struct ClassificationSettingsTab: View {
    @ObservedObject var controller: AutomationController

    var body: some View {
        Form {
            Section("직접 확인하고 수정") {
                Text("아래 내용만 개인 맞춤 분류에 사용합니다. 앱 내부에 숨은 중요/무시 발신자 목록을 두지 않습니다.")
                    .font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $controller.briefingUserInstructions)
                    .font(.body.monospaced()).frame(minHeight: 130)
            }
            Section("항상 중요") {
                TextEditor(text: $controller.briefingImportantPatternsText)
                    .font(.body.monospaced()).frame(minHeight: 80)
                Text("발신자·도메인·제목·본문에 포함될 문자열을 한 줄에 하나씩 입력합니다. 중요 규칙은 무시 규칙보다 우선합니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("학업 · 과제") {
                TextEditor(text: $controller.briefingAcademicInstructions)
                    .font(.body.monospaced()).frame(minHeight: 140)
                Text("단어 일치가 아니라 과목 맥락과 실제 성적·출석 불이익을 모델이 함께 읽습니다. 이 기준에 맞는 항목만 보관함의 ‘과제’로 올라갑니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("관심 분야") {
                TextEditor(text: $controller.briefingInterestPatternsText)
                    .font(.body.monospaced()).frame(minHeight: 80)
                Text("여기 적힌 분야의 포럼·특강·모집 공지는 한 단계 위로 올라갑니다. 참가 신청이 열려 있으면 할 일, 정보뿐이면 확인 항목이 됩니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("항상 무시") {
                TextEditor(text: $controller.briefingIgnoredPatternsText)
                    .font(.body.monospaced()).frame(minHeight: 80)
                Text("무시 규칙과 일치한 항목은 본문 요약과 모델 분석에서 제외되고 건수만 기록됩니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                HStack {
                    Button("저장", action: controller.saveBriefingPreferences)
                        .buttonStyle(.borderedProminent).tint(.snuBlue)
                    Button("기본값 복원", action: controller.resetBriefingPreferences)
                    Spacer()
                    if !controller.briefingPreferencesStatus.isEmpty {
                        Text(controller.briefingPreferencesStatus)
                            .font(.caption).foregroundStyle(.secondary)
                            .transition(.appBanner)
                    }
                }
                .animation(.appContent, value: controller.briefingPreferencesStatus)
            }
        }
        .formStyle(.grouped)
    }
}

struct TranscriptionSettingsTab: View {
    @ObservedObject var controller: AutomationController
    @StateObject private var catalog = SummaryModelCatalog()
    @State private var diarizationToken = ""
    @State private var diarizationTokenStatus = ""
    @State private var googleAIStudioKey = ""
    @State private var googleAIStudioKeyStatus = ""

    var body: some View {
        Form {
            Section("기본값") {
                Picker("언어", selection: $controller.transcriptionLanguage) { ForEach(TranscriptionLanguage.allCases) { Text($0.title).tag($0) } }
                Picker("인식 모델", selection: $controller.asrModel) { ForEach(ASRModelChoice.allCases) { Text($0.title).tag($0) } }
                Text(controller.asrModel.explanation).font(.caption).foregroundStyle(.secondary)
                Picker("시간 표시", selection: $controller.transcriptionTimestampMode) { ForEach(TranscriptionTimestampMode.allCases) { Text($0.title).tag($0) } }
                Text("녹음·전사 화면에서 이번 전사만 다르게 지정할 수도 있습니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("화자 구분") {
                Picker("분리 모델", selection: $controller.diarization) { ForEach(DiarizationChoice.allCases) { Text($0.title).tag($0) } }
                Text(controller.diarization.explanation).font(.caption).foregroundStyle(.secondary)
                SecureField("Hugging Face pyannote 토큰 (hf_…)", text: $diarizationToken)
                HStack {
                    Button("Keychain에 저장") {
                        do {
                            try TranscriptionService.saveDiarizationToken(diarizationToken)
                            diarizationToken = ""
                            diarizationTokenStatus = "Keychain에 저장했습니다."
                        } catch {
                            diarizationTokenStatus = error.localizedDescription
                        }
                    }
                    .disabled(diarizationToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if !diarizationTokenStatus.isEmpty {
                        Text(diarizationTokenStatus).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text("Community-1 또는 Legacy 3.1을 쓰려면 해당 Hugging Face 모델 약관을 승인한 토큰이 필요합니다. 토큰은 저장소가 아닌 macOS Keychain에만 저장됩니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("AI 정리") {
                Picker("자동요약 모델", selection: $controller.summaryModel) {
                    if GoogleAIStudio.isRemote(controller.summaryModel) {
                        if !catalog.remoteModels.contains(GoogleAIStudio.modelID(controller.summaryModel)) {
                            Text("\(GoogleAIStudio.modelID(controller.summaryModel)) · 목록 확인 필요").tag(controller.summaryModel)
                        }
                    } else if !catalog.models.contains(controller.summaryModel) {
                        Text("\(controller.summaryModel) · 설치 확인 필요").tag(controller.summaryModel)
                    }
                    Section("이 Mac") {
                        ForEach(catalog.models, id: \.self) { Text($0).tag($0) }
                    }
                    Section("Google AI Studio · 클라우드") {
                        ForEach(catalog.remoteModels, id: \.self) { Text($0).tag(GoogleAIStudio.tag($0)) }
                    }
                }
                HStack {
                    Button(catalog.isLoading ? "확인 중…" : "모델 목록 새로고침") { catalog.refresh() }
                        .disabled(catalog.isLoading)
                    if let error = catalog.error { Text(error).font(.caption).foregroundStyle(.orange) }
                }
                HStack {
                    SecureField("Google AI Studio API 키", text: $googleAIStudioKey)
                    Button("키 저장") {
                        do {
                            try GoogleAIStudio.saveKey(googleAIStudioKey)
                            googleAIStudioKey = ""
                            googleAIStudioKeyStatus = "Keychain에 저장했습니다."
                            catalog.refresh()
                        } catch {
                            googleAIStudioKeyStatus = error.localizedDescription
                        }
                    }
                    .disabled(googleAIStudioKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if !googleAIStudioKeyStatus.isEmpty || catalog.remoteError != nil || catalog.hasRemoteKey {
                    Text(catalog.remoteError ?? (googleAIStudioKeyStatus.isEmpty ? "Google AI Studio 키가 Keychain에 있습니다." : googleAIStudioKeyStatus))
                        .font(.caption)
                        .foregroundStyle(catalog.remoteError == nil ? Color.secondary : Color.orange)
                }
                Toggle("전사 완료 후 자동으로 AI 정리", isOn: $controller.automaticallyOrganizeTranscripts)
                Picker("기본 정리 유형", selection: $controller.organizationKind) {
                    ForEach(TranscriptOrganizationKind.allCases) { Text($0.title).tag($0) }
                }
                Picker("상세도", selection: $controller.organizationDetailLevel) {
                    ForEach(TranscriptOrganizationDetail.allCases) { Text($0.title).tag($0) }
                }
                if GoogleAIStudio.isRemote(controller.summaryModel) {
                    Text("Google AI Studio를 고르면 정리할 전사 원문이 Google 서버로 전송됩니다. 무료 등급 키는 Google이 입력을 제품 개선에 쓸 수 있으니, 민감한 녹음은 이 Mac의 모델로 정리하세요. 키는 저장소가 아닌 macOS Keychain에만 저장됩니다.")
                        .font(.caption).foregroundStyle(.orange)
                } else {
                    Text("브리핑과 독립적인 로컬 요약 모델입니다. 새 설정은 다음에 대기열에 넣는 작업부터 적용됩니다. 모델 다운로드나 클라우드 사용은 하지 않습니다.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                DisclosureGroup("자동 판단 / 수업 정리 프롬프트") {
                    TextEditor(text: $controller.lectureOrganizationPrompt).font(.body.monospaced()).frame(minHeight: 130)
                }
                DisclosureGroup("회의 정리 프롬프트") {
                    TextEditor(text: $controller.meetingOrganizationPrompt).font(.body.monospaced()).frame(minHeight: 130)
                }
                DisclosureGroup("세미나 / 일반 정리 프롬프트") {
                    TextEditor(text: $controller.generalOrganizationPrompt).font(.body.monospaced()).frame(minHeight: 130)
                }
                HStack {
                    Button("저장") { controller.saveOrganizationPreferences() }
                        .buttonStyle(.borderedProminent).tint(.snuBlue)
                    Button("기본 프롬프트로 복원") { controller.resetOrganizationPrompts() }
                    Spacer()
                    if !controller.organizationPreferencesStatus.isEmpty {
                        Text(controller.organizationPreferencesStatus)
                            .font(.caption).foregroundStyle(.secondary)
                            .transition(.appBanner)
                    }
                }
                .animation(.appContent, value: controller.organizationPreferencesStatus)
            }
        }
        .formStyle(.grouped)
        .onAppear { catalog.refresh() }
        .onChange(of: controller.summaryModel) { controller.saveOrganizationPreferences() }
        .onChange(of: controller.automaticallyOrganizeTranscripts) { controller.saveOrganizationPreferences() }
        .onChange(of: controller.organizationKind) { controller.saveOrganizationPreferences() }
        .onChange(of: controller.organizationDetailLevel) { controller.saveOrganizationPreferences() }
    }
}

struct ToolSettingsTab: View {
    @ObservedObject var controller: AutomationController

    var body: some View {
        Form {
            Section("문서 인식") {
                Picker("인식 방식", selection: $controller.documentMode) { ForEach(DocumentRecognitionMode.allCases) { Text($0.title).tag($0) } }
                Text(controller.documentMode.detail).font(.caption).foregroundStyle(.secondary)
            }
            Section("누끼 따기") {
                Picker("누끼 모델", selection: $controller.mattingModel) { ForEach(MattingModelChoice.allCases) { Text($0.title).tag($0) } }
                Text(controller.mattingModel.detail).font(.caption).foregroundStyle(.secondary)
                Text("모델은 마지막 사진 이후 5분이 지나면 스스로 메모리에서 내려가고, 앱을 끄면 함께 종료됩니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

struct IntegrationStatusRow<Trailing: View>: View {
    let symbol: String
    let title: String
    let detail: String
    let status: String
    @ViewBuilder let trailing: () -> Trailing

    init(symbol: String, title: String, detail: String, status: String, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.symbol = symbol
        self.title = title
        self.detail = detail
        self.status = status
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .foregroundStyle(Color.snuBlueLabel)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                // Empty on purpose for the rows that describe scope rather than
                // state: a row with nothing live to report should print nothing,
                // not a reassuring constant.
                if !status.isEmpty {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(status == "허용됨" ? .green : .secondary)
                }
                trailing()
            }
        }
    }
}

extension IntegrationStatusRow where Trailing == EmptyView {
    init(symbol: String, title: String, detail: String, status: String) {
        self.init(symbol: symbol, title: title, detail: detail, status: status) { EmptyView() }
    }
}

/// 녹음·전사.
///
/// This used to exist twice: once as a sidebar screen and once as a separate
/// `Window` scene that nothing in the app could open, and the two showed
/// *different* controls — the unreachable window had the four transcription
/// pickers, the sidebar one had none, so the only way to change the model from
/// the main window was to go to 설정. There is now one screen, and it has them.
struct DictationSettingsSection: View {
    @ObservedObject var dictation: DictationController

    var body: some View {
        Section("전역 받아쓰기") {
            Picker("단축키", selection: $dictation.shortcut) {
                ForEach(DictationShortcut.allCases) { Text($0.title).tag($0) }
            }
            Text(dictation.status)
                .font(.caption)
                .foregroundStyle(dictation.shortcutRegistered || dictation.shortcut == .disabled ? Color.secondary : Color.red)
            Picker("인식 모델", selection: $dictation.asrModel) {
                ForEach(ASRModelChoice.allCases) { Text($0.title).tag($0) }
            }
            Text("받아쓰기는 짧은 문장을 즉시 처리해야 하므로 가장 빠른 모델을 권장합니다.")
                .font(.caption).foregroundStyle(.secondary)
            Picker("언어", selection: $dictation.language) {
                ForEach(TranscriptionLanguage.allCases) { Text($0.title).tag($0) }
            }
            Toggle("변환 후 커서 위치에 자동으로 붙여넣기", isOn: $dictation.pastesAutomatically)
            if dictation.pastesAutomatically && !dictation.accessibilityGranted {
                HStack {
                    Text("자동 붙여넣기에는 손쉬운 사용 권한이 필요합니다. 허용 후 앱을 다시 실행해 주세요.")
                        .font(.caption).foregroundStyle(.orange)
                    Button("설정 열기") { dictation.openAccessibilitySettings() }
                        .buttonStyle(.bordered)
                }
            }
            Text("단축키를 한 번 누르면 녹음, 다시 누르면 변환합니다. 결과는 항상 클립보드에 복사되며 녹음 파일은 변환 직후 삭제됩니다.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
