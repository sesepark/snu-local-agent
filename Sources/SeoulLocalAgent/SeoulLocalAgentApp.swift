import SwiftUI
import AppKit
import PhotosUI
import UniformTypeIdentifiers
import AVFoundation
import Combine

@main
struct SeoulLocalAgentApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var controller = AutomationController()

    init() {
        // 프린트 업로드·미디어 러너처럼 자식 프로세스의 stdin으로 쓰는 길이 여럿이다.
        // 그 자식이 먼저 끝나거나 취소로 죽은 뒤에 한 번 더 쓰면, 기본 동작인 SIGPIPE가
        // 앱 전체를 끝낸다(업로드 중 "인쇄 취소"로 재현됨). 무시하면 그 쓰기는 EPIPE
        // 오류로 돌아오고, 각 경로의 catch가 이미 그것을 처리한다.
        signal(SIGPIPE, SIG_IGN)
        // Google AI Studio 키를 화면이나 파일에 남기지 않고 넣는 길: 표준 입력으로 받은
        // 키를 이 앱의 서명으로 키체인에 저장하고, 목록 요청 한 번으로 키가 통하는지 본다.
        // 앱이 직접 만든 항목이어야 창 없이 도는 정리도 허락 창 없이 읽는다 — 터미널의
        // `security` 명령으로 만든 항목은 앱이 비대화형으로 읽지 못한다.
        //   … | SeoulLocalAgent.app/Contents/MacOS/SeoulLocalAgent --save-google-ai-studio-key
        if CommandLine.arguments.contains("--save-google-ai-studio-key") {
            let key = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
            do {
                try GoogleAIStudio.saveKey(key)
                let done = DispatchSemaphore(value: 0)
                nonisolated(unsafe) var outcome: Result<[String], Error> = .success([])
                Task.detached {
                    do { outcome = .success(try await GoogleAIStudio.listModels()) } catch { outcome = .failure(error) }
                    done.signal()
                }
                done.wait()
                let models = try outcome.get()
                print("✅ Google AI Studio 키 저장·확인 완료 · 정리에 쓸 수 있는 모델 \(models.count)개")
                print("   \(models.filter { GoogleAIStudio.fallbackModels.contains($0) }.joined(separator: ", "))")
                exit(EXIT_SUCCESS)
            } catch {
                print("❌ \(error.localizedDescription)")
                exit(EXIT_FAILURE)
            }
        }
        // 서명이 바뀐 뒤 키체인 항목마다 이 앱이 창 없이 읽을 수 있는지 본다. 값은 꺼내 보이지
        // 않는다. `--authorize`를 함께 주면 막힌 항목마다 macOS의 키체인 창을 띄운다 —
        // 거기서 '항상 허용'을 고르면 브리핑처럼 창 없이 도는 수집도 다시 읽는다.
        if CommandLine.arguments.contains("--keychain-check") {
            let authorize = CommandLine.arguments.contains("--authorize")
            var blocked = false
            for item in Keychain.knownItems {
                var access = Keychain.access(service: item.service, account: item.account)
                if access == .needsApproval, authorize {
                    _ = Keychain.requestAccessInteractively(service: item.service, account: item.account)
                    access = Keychain.access(service: item.service, account: item.account)
                }
                switch access {
                case .readable: print("✅ \(item.label): 창 없이 읽힘")
                case .missing: print("— \(item.label): 저장된 값 없음")
                case .needsApproval:
                    blocked = true
                    print("⚠️ \(item.label): 키체인 허락 필요\(authorize ? " · '항상 허용'을 고르지 않았습니다" : "")")
                }
            }
            exit(blocked ? EXIT_FAILURE : EXIT_SUCCESS)
        }
        // 서명이 바뀐 뒤 처음 열 때 쓰는 한 번짜리 길: 캘린더·미리 알림 허락 창을 띄우고,
        // 메시지를 읽지 못하면 전체 디스크 접근 설정을 연다. 사람이 앞에 있을 때만 준다.
        //   open dist/SeoulLocalAgent.app --args --request-permissions
        if CommandLine.arguments.contains("--request-permissions") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                if CalendarWriter.eventAccess() != .fullAccess { try? await CalendarWriter.requestEventAccess() }
                if CalendarWriter.reminderAccess() != .fullAccess { try? await CalendarWriter.requestReminderAccess() }
                if ConnectionProbe.messages().state == .failed,
                   let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
        // A board that quietly changes its markup would otherwise show up as a
        // silent zero inside a briefing. This reports each site on its own.
        if CommandLine.arguments.contains("--web-notices-check") {
            Task {
                for (site, result) in await WebNoticeSource().inspect() {
                    switch result {
                    case .success(let entries):
                        let sample = entries.first.map { " · 예: \($0.title.prefix(40))" } ?? ""
                        print("\(entries.isEmpty ? "⚠️" : "✅") \(site.name) \(entries.count)건\(sample)")
                    case .failure(let error):
                        print("❌ \(site.name) 실패: \(error.localizedDescription)")
                    }
                }
                exit(EXIT_SUCCESS)
            }
        }
        // eTL도 게시판과 같은 이유로 따로 확인할 수 있어야 한다. 수집을 진짜로 돌리면
        // 기준선과 알림 단계를 써 버려서, 확인이 다음 브리핑의 내용을 바꾼다.
        if CommandLine.arguments.contains("--etl-check") {
            Task {
                do {
                    let found = try await ETLSource().inspect()
                    guard !found.courses.isEmpty else {
                        print("⚠️ eTL: 수강 중인 과목을 찾지 못했습니다.")
                        exit(EXIT_SUCCESS)
                    }
                    print("✅ eTL \(found.semester) · \(found.courses.count)과목")
                    print("   \(found.courses.map(\.shortName).joined(separator: ", "))")
                    let announcementSample = found.announcements.first.map { " · 예: \($0.title.prefix(40))" } ?? ""
                    print("   공지(최근 14일) \(found.announcements.count)건\(announcementSample)")
                    print("   마감 남은 과제 \(found.upcoming.count)건")
                    for row in found.upcoming.prefix(8) {
                        let due = row.assignment.dueAt.map(ETLSource.dueText) ?? "마감 미정"
                        let days = row.assignment.dueAt.map { "D-\(ETLDigestStore.daysUntil($0, from: Date()))" } ?? ""
                        let late = row.assignment.lateWindow.map { " (지각 제출 \(ETLSource.dueText($0))까지)" } ?? ""
                        print("     · [\(row.course.shortName)] \(row.assignment.name) — \(due) \(days)\(late)")
                    }
                    print("   마감 지난 미제출 \(found.missing.count)건")
                    for row in found.missing.prefix(5) {
                        let due = row.dueAt.map(ETLSource.dueText) ?? "마감 미정"
                        print("     · \(row.name) — \(due)")
                    }
                    let unread = found.conversations.filter(\.isUnread).count
                    print("   쪽지(최근 14일) \(found.conversations.count)건, 안 읽음 \(unread)건")
                    for row in found.conversations.prefix(5) {
                        print("     · [\(row.contextName ?? "쪽지")] \(row.shortSubject.prefix(50))")
                    }
                    print("   앞으로의 수업 일정 \(found.events.count)건")
                    for row in found.events.prefix(5) {
                        let start = row.startAt.map(ETLSource.dueText) ?? "시각 미정"
                        print("     · [\(row.contextName ?? "eTL")] \(row.title.prefix(40)) — \(start)")
                    }
                    // 실제로 수집하면 무엇이 브리핑에 올라가고 달력에 무엇이 놓이는지까지
                    // 보여 준다. 기억과 스냅샷을 임시 폴더로 돌려 두었으므로 진짜 수집 경로를
                    // 그대로 타면서도 기준선·알림 단계·달력 파일 어느 것도 건드리지 않는다 —
                    // 확인했다는 이유로 다음 브리핑이 달라지지 않아야 한다.
                    let scratch = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                        .appending(path: "etl-check-\(UUID().uuidString)", directoryHint: .isDirectory)
                    try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
                    var probe = ETLSource()
                    probe.storeURL = scratch.appending(path: "etl-seen.json")
                    probe.snapshotURL = scratch.appending(path: "etl-deadlines.json")
                    // 진짜 기억을 **복사해서** 쓴다. 빈 폴더로 두면 이 실행이 첫 수집이 되어
                    // 공지도 쪽지도 기준선에 걸려 하나도 안 올라오고, 확인 화면이 "0건"이라고
                    // 거짓말을 한다. 사본이므로 진짜 파일은 그대로다.
                    try? FileManager.default.copyItem(at: ETLDigestStore.url, to: probe.storeURL)
                    let harvest = await probe.collect(persists: true)
                    print("   지금 수집하면 올라갈 항목 \(harvest.items.count)건")
                    for item in harvest.items.prefix(8) {
                        print("     · [\(item.account)] \(item.subject)")
                    }
                    let snapshot = ETLDeadlineSnapshot.load(url: probe.snapshotURL)
                    let open = snapshot.entries.filter { $0.kind == .assignment && !$0.isSettled }
                    let settled = snapshot.entries.filter(\.isSettled).count
                    print("   달력이 그릴 것 \(snapshot.dated.count)건 (남은 과제 \(open.count) · 제출·면제로 접힐 것 \(settled) · 수업 일정 \(snapshot.entries.filter { $0.kind == .event }.count))")
                    for row in snapshot.dated.prefix(6) {
                        let when = row.date.map(ETLSource.dueText) ?? "날짜 미정"
                        print("     · [\(row.courseName)] \(row.title.prefix(36)) — \(when)\(row.isSettled ? " · 접힘" : "")")
                    }
                    for warning in harvest.warnings { print("   ⚠︎ \(warning)") }
                    // `defer`로 지울 수 없다. 이 블록은 `exit`로 끝나고, `exit`는 defer를
                    // 돌리지 않은 채 프로세스를 세운다 — 그러면 확인할 때마다 임시 폴더가 쌓인다.
                    try? FileManager.default.removeItem(at: scratch)
                } catch {
                    print("❌ eTL 실패: \(error.localizedDescription)")
                }
                exit(EXIT_SUCCESS)
            }
        }
        // The same probes 설정 › 연결 상태 runs, on the terminal. Worth having
        // separately: this is the check you want when the app will not start, or
        // when you want to see the answer without a window in the way.
        if CommandLine.arguments.contains("--connection-check") {
            Task {
                var failed = false
                for check in await ConnectionHealthReport.run() {
                    let mark = switch check.state {
                    case .ok: "✅"
                    case .warning: "⚠️"
                    case .failed: "❌"
                    case .checking: "…"
                    }
                    if check.state == .failed { failed = true }
                    print("\(mark) \(check.title): \(check.summary)")
                    if let detail = check.detail, !detail.isEmpty {
                        detail.split(separator: "\n").forEach { print("     \($0)") }
                    }
                }
                print("• \(BriefingHealth.load().summary())")
                exit(failed ? EXIT_FAILURE : EXIT_SUCCESS)
            }
        }
        // The same idea as `--connection-check`, for the robot: open the tunnel,
        // read the console's status, pull one frame from each camera and report
        // whether anything was left running. Useful when the arms will not start
        // and the question is whether this Mac can reach the server at all.
        // 분류 프롬프트에 실려 가는 교정 예시를 파일로 꺼낸다. 창을 열지 않는다.
        //
        // `scripts/eval/briefing-eval.py`가 이것을 읽어 **넣은 쪽과 뺀 쪽을 나란히**
        // 재기 위한 것이다. 예시를 파이썬에서 다시 만들면 앱이 실제로 보내는 것과
        // 조용히 달라지므로, 만드는 곳은 이 한 군데로 둔다.
        if let index = CommandLine.arguments.firstIndex(of: "--export-corrections"),
           index + 1 < CommandLine.arguments.count {
            let path = CommandLine.arguments[index + 1]
            Task { @MainActor in
                let model = BriefingArchiveModel()
                let corrections = model.corrections
                let block = ClassificationLearning.promptBlock(from: corrections) ?? ""
                do {
                    try block.write(toFile: path, atomically: true, encoding: .utf8)
                    let lines = block.isEmpty ? 0 : block.split(separator: "\n").filter { $0.hasPrefix("- ") }.count
                    print("✅ 교정 \(corrections.count)건 중 \(lines)줄을 \(path)에 적었습니다 (\(block.count)자)")
                    exit(EXIT_SUCCESS)
                } catch {
                    print("❌ 쓰지 못했습니다: \(error.localizedDescription)")
                    exit(EXIT_FAILURE)
                }
            }
        }
        // 프린터까지 가는 길을 창 없이 확인한다. 집 주소와 밖에서 쓸 주소를 따로 두드리므로,
        // "지금 있는 곳에서만 되는" 상태를 여기서 잡을 수 있다.
        if CommandLine.arguments.contains("--printer-check") {
            Task { @MainActor in
                exit(await PrintConnectionCheck.run() ? EXIT_SUCCESS : EXIT_FAILURE)
            }
        }
        // 터미널에서 바로 인쇄한다. 화면이 쓰는 것과 **같은** 준비·조판·명령·지켜보기를
        // 그대로 쓴다. `--print-hold`를 함께 주면 큐에 잡아 둔 채 넣어, 종이를 쓰지 않고
        // 이 길 전체를 확인할 수 있다.
        // 화면을 열지 않고 미리보기를 파일로 꺼낸다. 미리보기와 실제가 같은지 대조하는
        // 자리이기도 하다 — 함께 남기는 PDF가 서버로 갈 바로 그 파일이다.
        if let index = CommandLine.arguments.firstIndex(of: "--print-preview"), index + 2 < CommandLine.arguments.count {
            let input = CommandLine.arguments[index + 1]
            let output = CommandLine.arguments[index + 2]
            let sheet = CommandLine.arguments.count > index + 3
                ? (Int(CommandLine.arguments[index + 3]) ?? 1) - 1 : 0
            Task { @MainActor in
                exit(await PrintPreviewCommandLine.run(input: input, output: output, sheet: max(0, sheet)) ? EXIT_SUCCESS : EXIT_FAILURE)
            }
        } else if let index = CommandLine.arguments.firstIndex(of: "--print") {
            let paths = CommandLine.arguments[(index + 1)...].prefix { !$0.hasPrefix("--") }
            let holding = CommandLine.arguments.contains("--print-hold")
            // 종이 위의 길이가 파일의 길이와 같아야 하는 인쇄물(캘리브레이션 표적 같은 것).
            // 저장해 둔 설정을 읽지도 덮어쓰지도 않고, 배율을 건드리는 항목을 모두 끈다.
            let exact = CommandLine.arguments.contains("--print-exact")
            Task { @MainActor in
                exit(await PrintCommandLine.run(paths: Array(paths), holding: holding, exact: exact) ? EXIT_SUCCESS : EXIT_FAILURE)
            }
        }
        // `--briefing-shadow` runs the whole pipeline and prints the report
        // without touching stored state; `--briefing-write` also saves it and
        // exports it to Notion, which is now an explicit extra step rather than
        // the last phase of every run.
        let shadow = CommandLine.arguments.contains("--briefing-shadow")
        let write = CommandLine.arguments.contains("--briefing-write")
        if shadow || write {
            Task {
                do {
                    let service = BriefingService()
                    var briefing = try await service.run(range: .day3, persists: write) { _, message, _ in
                        FileHandle.standardError.write(Data((message + "\n").utf8))
                    }
                    if write { briefing.notionURL = try await service.exportToNotion(briefing) }
                    if shadow { FileHandle.standardOutput.write(Data(service.markdownPreview(briefing).utf8)) }
                    if write { FileHandle.standardOutput.write(Data((briefing.notionURL?.absoluteString ?? "") .utf8)) }
                    exit(EXIT_SUCCESS)
                } catch {
                    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                    exit(EXIT_FAILURE)
                }
            }
        }
    }

    var body: some Scene {
        // `Window`, not `WindowGroup`: there is one workspace and no reason for
        // a second copy of it. A `WindowGroup` hands out a new window on every
        // ⌘N and on every `openWindow`, so 앱 열기 kept stacking duplicates;
        // a `Window` is unique, and opening it again just brings it forward.
        //
        // It also comes first on purpose. While `MenuBarExtra` was the leading
        // scene, SwiftUI treated *it* as the app's primary scene and launching
        // the app opened nothing at all — the only way in was the menu bar's own
        // 앱 열기 button, which is why that button existed.
        Window("서울대 로컬 에이전트", id: "main") {
            MainWorkspaceView(controller: controller)
        }
        .defaultSize(width: 1120, height: 780)
        .windowResizability(.contentMinSize)
        .commands {
            AppCommands(controller: controller)
            FilePasteCommands()
        }

        MenuBarExtra {
            MenuContentView(controller: controller)
        } label: {
            // 창을 닫아도 앱은 여기 남는다. 그때 마이크가 열려 있는지 알 수 있는 곳은
            // 이 아이콘뿐이므로, 받아쓰기뿐 아니라 강의 녹음도 함께 비춘다.
            Label("서울대 로컬 에이전트", systemImage: controller.audioRecorder.isRecording || controller.dictation.isRecording ? "mic.circle.fill" : (controller.isRunning ? "graduationcap.circle.fill" : "graduationcap.circle"))
        }
        .menuBarExtraStyle(.window)

        // ⌘, — the only place settings live now. They used to be an eighth
        // sidebar row holding nine sections in one endless scroll.
        Settings {
            SettingsWindow(controller: controller)
        }
    }
}

/// The menu bar. The app had no `commands` block at all, so it shipped without
/// ⌘, , without a way to start a run from the keyboard, and without section
/// switching — every action needed the mouse.
private struct AppCommands: Commands {
    @ObservedObject var controller: AutomationController
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("화면 찾기…") { controller.showsCommandPalette = true }
                .keyboardShortcut("k", modifiers: .command)
            Button("인박스 정리 시작") { controller.startBriefing() }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(controller.isRunning)
            Button("실행 중지") { controller.stopBriefing() }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(!controller.isRunning)
        }
        CommandGroup(before: .toolbar) {
            // Divided the way the sidebar is: eleven screens in one undivided
            // run is a menu nobody reads to the bottom of.
            ForEach(AppSection.Group.allCases) { group in
                ForEach(group.members.filter { $0 != .settings }) { item in
                    Button(item.title) { controller.section = item }
                        .keyboardShortcut(item.shortcut, modifiers: item.shortcutModifiers)
                }
                Divider()
            }
        }
        CommandGroup(replacing: .help) {
            Button("서울대 로컬 에이전트 창 열기") {
                openWindow(id: "main")
                NSApp.activate()
            }
        }
    }
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Checking the dark palette used to mean flipping the whole system's
        // appearance; this darkens only this app so the two schemes can be
        // compared without disturbing anything else.
        if CommandLine.arguments.contains("--force-dark") {
            NSApp.appearance = NSAppearance(named: .darkAqua)
        } else if CommandLine.arguments.contains("--force-light") {
            NSApp.appearance = NSAppearance(named: .aqua)
        }
        // Same purpose as `--section`: reaching a screen without a keystroke, so
        // the app can be looked at while it runs without taking the machine away
        // from whoever is using it.
        if CommandLine.arguments.contains("--settings") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                MainActor.assumeIsolated { Self.openSettingsWindow() }
            }
        }
        // 화면을 찍어 확인하는 법. **한때 이 자리에 되지 않는 방법이 적혀 있었다.**
        //
        // "뒤에서 띄운 창을 맨 뒤로 보내면 포커스를 빼앗지 않고 찍을 수 있다"는 설명만 남고
        // 코드는 없었는데, 실제로 해 보면 되지 않는다(2026-09-07 확인). `open -g`로 띄운
        // SwiftUI 창은 `NSWindow`로는 1510×1067라고 답하지만 한 번도 화면에 올라간 적이 없어
        // 표면이 없고, `CGWindowList`에는 143×184의 껍데기로 잡힌다.
        // `orderBack`·`orderFrontRegardless`·`setIsVisible(true)`·`makeKeyAndOrderFront`
        // 어느 것도 그 표면을 만들지 못했다. 창이 그려지려면 **앞으로 나와야 한다.**
        //
        //     open -a dist/SeoulLocalAgent.app --args --section archive
        //     screencapture -x -o -l <창 번호>   # CGWindowListCopyWindowInfo로 얻는다
        //
        // 찍히지 않으면 먼저 **화면 잠금**을 본다. 잠겨 있으면 어떤 앱도 앞으로 나오지 못하고
        // 창은 그려지지 않는다 — 그때 `NSApp.activate(ignoringOtherApps:)`도 소용없다.
        //
        //     ioreg -n Root -d1 -a   # CGSSessionScreenIsLocked 를 본다
        //
        // Process discovery performs blocking system I/O and must never hold
        // SwiftUI's main thread during launch.
        DispatchQueue.global(qos: .utility).async {
            ActiveProcessRegistry.shared.terminateOrphanedRunners()
        }
    }

    /// 설정 창을 연다. **판올림을 타지 않게 세 갈래로 시도한다.**
    ///
    /// `showSettingsWindow:` 하나만 부르고 있었는데 macOS 26에서는 아무 일도 일어나지
    /// 않았다 — 오류도 없이 조용히. 그래서 `--settings`로 띄워 두고 화면을 확인하려던
    /// 것이 되지 않았고, 그 사실조차 창이 안 뜨는 것으로만 보였다. 점검용 인자는 조용히
    /// 실패하면 없는 것만 못하다.
    ///
    /// 마지막 갈래가 메뉴 항목이다. 이름이 무엇이든 `설정`을 여는 항목은 앱 메뉴에 반드시
    /// 있고, 그것을 눌러 주는 것은 사람이 ⌘,를 치는 것과 같은 길이다.
    @MainActor
    private static func openSettingsWindow() {
        for name in ["showSettingsWindow:", "showPreferencesWindow:"] {
            if NSApp.sendAction(Selector((name)), to: nil, from: nil) { return }
        }
        guard let appMenu = NSApp.mainMenu?.items.first?.submenu else { return }
        for item in appMenu.items where item.title.contains("설정") || item.title.contains("Settings") {
            guard let action = item.action else { continue }
            NSApp.sendAction(action, to: item.target, from: item)
            return
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // 순서가 뜻을 갖는다. **사람이 만든 것을 먼저 지키고, 자원 반납은 그 다음이다.**
        //
        // 아래의 반납들은 하나하나가 최대 몇 초씩 기다린다(카메라 2대에 4초, 터널에 3.5초,
        // 자식 프로세스 하나에 2초). 다 합치면 십수 초인데, 로그아웃·재시동으로 끝날 때
        // macOS는 그만큼 기다려 주지 않고 앱을 끊어 버린다. 저장이 뒤에 있으면 바로 그때
        // 사라진다 — 마지막으로 듣던 자리와 방금 고친 서버 주소가 실제로 그랬다.
        //
        // 녹음이 맨 앞인 이유는 따로 있다. `AVAudioRecorder`는 `stop()`을 불러야 색인을
        // 쓰므로, 여기서 닫지 않으면 그 강의는 어떤 재생기도 열지 못하는 파일이 된다.
        AudioRecorder.current?.stopNow()

        // 여기서부터는 이 앱이 가져간 자원을 돌려주는 일이다.
        // The 누끼 runner stays resident between photos, so it gets an explicit
        // close-then-terminate-then-kill pass that returns only once it is gone.
        // Everything else is a short-lived child that `terminateAll` covers.
        let cleanup = DispatchGroup()
        cleanup.enter()
        DispatchQueue.global(qos: .utility).async { MattingDaemon.shared.shutdownNow(); cleanup.leave() }
        // Same for the 소리 다듬기 · 화질 올리기 runner, which also keeps a torch
        // model warm between files.
        cleanup.enter()
        DispatchQueue.global(qos: .utility).async { MediaDaemon.shared.shutdownNow(); cleanup.leave() }
        // 프린트 탭이 만든 임시 PDF. 보낸 뒤에도 목록에 남아 있으므로 앱이 끝날 때 치운다 —
        // 원본은 여기서 지우는 대상이 아니고, 지워지지도 않는다.
        PrintModel.cleanUpOnQuit()
        // Tree, not just the direct child: the 정밀 문서 인식 helper starts a
        // local service of its own that would otherwise be left behind.
        _ = cleanup.wait(timeout: .now() + 3)
        ActiveProcessRegistry.shared.terminateAllTrees()
    }
}

@MainActor
final class AutomationController: ObservableObject {
    @Published var showsCommandPalette = false
    let compressionWorkspaceState = CompressionWorkspaceState()
    let cutoutWorkspaceState = CutoutWorkspaceState()
    let recordingWorkspaceState = RecordingWorkspaceState()
    let briefingWorkspaceState = BriefingWorkspaceState()
    let connectionHealth = ConnectionHealthModel()
    /// Lives here rather than in the split view so the ⌘1…⌘6 menu commands can
    /// move the selection; menu commands are outside the window's view tree.
    ///
    /// `--section <name>` picks the starting screen, which lets a screen be
    /// looked at in a background launch instead of by typing ⌘-number into a
    /// window that has to be frontmost to receive it.
    @Published var section: AppSection = {
        guard let index = CommandLine.arguments.firstIndex(of: "--section"),
              index + 1 < CommandLine.arguments.count,
              let requested = AppSection(rawValue: CommandLine.arguments[index + 1])
        else { return .overview }
        return requested
    }()
    var phase: RunPhase {
        get { briefingWorkspaceState.phase }
        set { briefingWorkspaceState.phase = newValue }
    }
    var detail: String {
        get { briefingWorkspaceState.detail }
        set { briefingWorkspaceState.detail = newValue }
    }
    @Published var selectedRange: CollectionRange {
        didSet { UserDefaults.standard.set(selectedRange.rawValue, forKey: "briefingRange") }
    }
    @Published var briefingQualityMode: BriefingQualityMode {
        didSet { UserDefaults.standard.set(briefingQualityMode.rawValue, forKey: "briefingQualityMode") }
    }
    @Published var briefingMaxActions: Int {
        didSet { UserDefaults.standard.set(briefingMaxActions, forKey: "briefingMaxActions") }
    }
    @Published var briefingMaxReferences: Int {
        didSet { UserDefaults.standard.set(briefingMaxReferences, forKey: "briefingMaxReferences") }
    }
    var briefingETA: TimeInterval? {
        get { briefingWorkspaceState.briefingETA }
        set { briefingWorkspaceState.briefingETA = newValue }
    }
    @Published var briefingUserInstructions: String
    @Published var briefingAcademicInstructions: String
    @Published var briefingIgnoredPatternsText: String
    @Published var briefingImportantPatternsText: String
    @Published var briefingInterestPatternsText: String
    @Published var briefingPreferencesStatus = ""
    @Published var calendarAuthorizationStatus = CalendarIntegration.authorizationDescription
    @Published var reminderAuthorizationStatus = CalendarIntegration.reminderAuthorizationDescription
    var lastBriefing: DailyBriefing? {
        get { briefingWorkspaceState.lastBriefing }
        set { briefingWorkspaceState.lastBriefing = newValue }
    }
    /// The briefings themselves, and what the reader has done with them.
    let briefingArchive = BriefingArchiveModel()
    /// Names and tags for the recording library, which had neither.
    let recordingOrganizer = RecordingOrganizer()
    /// 프린트 탭. 프린터는 집 서버에 USB로 붙어 있고, 이 Mac은 SSH 너머로 문서만 흘려보낸다.
    /// 설정하지 않으면 아무것도 하지 않는다.
    let printing = PrintModel()
    /// Today's schedule for the 개요 screen. Read on demand rather than kept in
    /// sync: EventKit is the source of truth and the screen is not always up.
    var todayEvents: [CalendarGlance] {
        get { briefingWorkspaceState.todayEvents }
        set { briefingWorkspaceState.todayEvents = newValue }
    }
    var errorMessage: String? {
        get { briefingWorkspaceState.errorMessage }
        set { briefingWorkspaceState.errorMessage = newValue }
    }
    /// What the last run managed, read back out of the checkpoint the pipeline
    /// already writes. `lastSuccessAt` and `lastError` were recorded from the
    /// first version and displayed by nothing, which is how a briefing went
    /// seventeen days stale while both screens said 대기 중.
    var briefingHealth: BriefingHealth {
        get { briefingWorkspaceState.briefingHealth }
        set { briefingWorkspaceState.briefingHealth = newValue }
    }
    /// Which pane ⌘, lands on. Lives here because the buttons that need to steer
    /// it — 연결 상태 점검 on 개요, 설정에서 변경 on 자동 브리핑 — are outside the
    /// settings window's own view tree.
    ///
    /// `--settings <이름>`으로 어느 탭을 열지 고를 수 있다. `--section`과 같은 이유로, 창을
    /// 눌러 보지 않고도 특정 화면을 확인할 수 있어야 하기 때문이다.
    @Published var settingsTab: SettingsTab = {
        guard let index = CommandLine.arguments.firstIndex(of: "--settings"),
              index + 1 < CommandLine.arguments.count,
              let requested = SettingsTab(rawValue: CommandLine.arguments[index + 1])
        else { return .briefing }
        return requested
    }()
    var isRunning: Bool {
        get { briefingWorkspaceState.isRunning }
        set { briefingWorkspaceState.isRunning = newValue }
    }
    var isTranscribing: Bool {
        get { recordingWorkspaceState.isTranscribing }
        set { recordingWorkspaceState.isTranscribing = newValue }
    }
    @Published var asrModel: ASRModelChoice {
        didSet { UserDefaults.standard.set(asrModel.rawValue, forKey: "asrModelChoice") }
    }
    @Published var diarization: DiarizationChoice {
        didSet { UserDefaults.standard.set(diarization.rawValue, forKey: "diarizationChoice") }
    }
    @Published var transcriptionTimestampMode: TranscriptionTimestampMode {
        didSet { UserDefaults.standard.set(transcriptionTimestampMode.rawValue, forKey: "transcriptionTimestampMode") }
    }
    @Published var transcriptionLanguage: TranscriptionLanguage {
        didSet { UserDefaults.standard.set(transcriptionLanguage.rawValue, forKey: "transcriptionLanguage") }
    }
    var transcriptionDetail: String {
        get { recordingWorkspaceState.transcriptionDetail }
        set { recordingWorkspaceState.transcriptionDetail = newValue }
    }
    /// 녹음이 어떻게 끝났는지. **전사 진행 줄과 따로 있어야 한다.**
    ///
    /// 예전에는 이 말도 `transcriptionDetail`에 적었는데, 그 줄은 전사가 도는 동안에만
    /// 화면에 나오고 그때는 진행률에 밀리지 않으려고 적기를 건너뛰었다. 그래서 녹음을
    /// 멈춰도 어디에도 아무 말이 나오지 않았다 — 전사 중이든 아니든. 녹음과 전사는 같이
    /// 도는 일이므로 말할 자리도 둘이어야 한다.
    var recordingStatus: String? {
        get { recordingWorkspaceState.recordingStatus }
        set { recordingWorkspaceState.recordingStatus = newValue }
    }
    var transcriptionStep: Int {
        get { recordingWorkspaceState.transcriptionStep }
        set { recordingWorkspaceState.transcriptionStep = newValue }
    }
    var transcriptionETA: TimeInterval? {
        get { recordingWorkspaceState.transcriptionETA }
        set { recordingWorkspaceState.transcriptionETA = newValue }
    }
    var transcriptionText: String {
        get { recordingWorkspaceState.transcriptionText }
        set { recordingWorkspaceState.transcriptionText = newValue }
    }
    var transcriptionError: String? {
        get { recordingWorkspaceState.transcriptionError }
        set { recordingWorkspaceState.transcriptionError = newValue }
    }
    var mostRecentRecording: URL? {
        get { recordingWorkspaceState.mostRecentRecording }
        set { recordingWorkspaceState.mostRecentRecording = newValue }
    }
    var recordings: [RecordingItem] {
        get { recordingWorkspaceState.recordings }
        set { recordingWorkspaceState.recordings = newValue }
    }
    var recordingLibraryStatus: String {
        get { recordingWorkspaceState.recordingLibraryStatus }
        set { recordingWorkspaceState.recordingLibraryStatus = newValue }
    }
    var downloadingRecordingIDs: Set<RecordingItem.ID> {
        get { recordingWorkspaceState.downloadingRecordingIDs }
        set { recordingWorkspaceState.downloadingRecordingIDs = newValue }
    }
    var selectedRecordingID: RecordingItem.ID? {
        get { recordingWorkspaceState.selectedRecordingID }
        set { recordingWorkspaceState.selectedRecordingID = newValue }
    }
    var selectedTranscriptRunID: UUID? {
        get { recordingWorkspaceState.selectedTranscriptRunID }
        set { recordingWorkspaceState.selectedTranscriptRunID = newValue }
    }
    var selectedOrganizationRunID: UUID? {
        get { recordingWorkspaceState.selectedOrganizationRunID }
        set { recordingWorkspaceState.selectedOrganizationRunID = newValue }
    }
    var transcribingRecordingID: RecordingItem.ID? {
        get { recordingWorkspaceState.transcribingRecordingID }
        set { recordingWorkspaceState.transcribingRecordingID = newValue }
    }
    var isOrganizingTranscript: Bool {
        get { recordingWorkspaceState.isOrganizingTranscript }
        set { recordingWorkspaceState.isOrganizingTranscript = newValue }
    }
    var organizationDetail: String {
        get { recordingWorkspaceState.organizationDetail }
        set { recordingWorkspaceState.organizationDetail = newValue }
    }
    var organizationError: String? {
        get { recordingWorkspaceState.organizationError }
        set { recordingWorkspaceState.organizationError = newValue }
    }
    var organizationETA: TimeInterval? {
        get { recordingWorkspaceState.organizationETA }
        set { recordingWorkspaceState.organizationETA = newValue }
    }
    @Published var automaticallyOrganizeTranscripts: Bool
    @Published var organizationKind: TranscriptOrganizationKind
    @Published var organizationDetailLevel: TranscriptOrganizationDetail
    @Published var lectureOrganizationPrompt: String
    @Published var meetingOrganizationPrompt: String
    @Published var generalOrganizationPrompt: String
    @Published var organizationPreferencesStatus = ""
    @Published var summaryModel: String
    var processingQueue: [ProcessingQueueItem] {
        get { recordingWorkspaceState.processingQueue }
        set { recordingWorkspaceState.processingQueue = newValue }
    }
    var activeProcessingItemID: UUID? {
        get { recordingWorkspaceState.activeProcessingItemID }
        set { recordingWorkspaceState.activeProcessingItemID = newValue }
    }
    var mediaURLText: String {
        get { recordingWorkspaceState.mediaURLText }
        set { recordingWorkspaceState.mediaURLText = newValue }
    }
    var isImportingMedia: Bool {
        get { recordingWorkspaceState.isImportingMedia }
        set { recordingWorkspaceState.isImportingMedia = newValue }
    }
    var mediaImportStatus: String {
        get { recordingWorkspaceState.mediaImportStatus }
        set { recordingWorkspaceState.mediaImportStatus = newValue }
    }
    var mediaImportError: String? {
        get { recordingWorkspaceState.mediaImportError }
        set { recordingWorkspaceState.mediaImportError = newValue }
    }
    var recognitionError: String? {
        get { documentRecognition.recognitionError }
        set { documentRecognition.recognitionError = newValue }
    }
    let documentRecognition = DocumentRecognitionModel()
    var isRecognizingDocument: Bool {
        get { documentRecognition.isRecognizingDocument }
        set { documentRecognition.isRecognizingDocument = newValue }
    }
    var recognizedText: String {
        get { documentRecognition.recognizedText }
        set { documentRecognition.recognizedText = newValue }
    }
    var recognizedSourceName: String {
        get { documentRecognition.recognizedSourceName }
        set { documentRecognition.recognizedSourceName = newValue }
    }
    var recognitionStatus: String {
        get { documentRecognition.recognitionStatus }
        set { documentRecognition.recognitionStatus = newValue }
    }
    var recognizedNoteText: String {
        get { documentRecognition.recognizedNoteText }
        set { documentRecognition.recognizedNoteText = newValue }
    }
    var recognizedTextIsMarkdown: Bool {
        get { documentRecognition.recognizedTextIsMarkdown }
        set { documentRecognition.recognizedTextIsMarkdown = newValue }
    }
    @Published var documentMode: DocumentRecognitionMode {
        didSet { UserDefaults.standard.set(documentMode.rawValue, forKey: "documentRecognitionMode") }
    }
    @Published var mattingModel: MattingModelChoice {
        didSet { UserDefaults.standard.set(mattingModel.rawValue, forKey: "mattingModel") }
    }
    @Published var cutoutBackground: CutoutBackground {
        didSet { UserDefaults.standard.set(cutoutBackground.rawValue, forKey: "cutoutBackground") }
    }
    @Published var cutoutCustomColor: Color {
        didSet { UserDefaults.standard.set(Self.hex(from: cutoutCustomColor), forKey: "cutoutCustomColor") }
    }
    var cutoutItems: [CutoutItem] {
        get { cutoutWorkspaceState.cutoutItems }
        set { cutoutWorkspaceState.cutoutItems = newValue }
    }
    var selectedCutoutIDs: Set<CutoutItem.ID> {
        get { cutoutWorkspaceState.selectedCutoutIDs }
        set { cutoutWorkspaceState.selectedCutoutIDs = newValue }
    }
    var isRemovingBackground: Bool {
        get { cutoutWorkspaceState.isRemovingBackground }
        set { cutoutWorkspaceState.isRemovingBackground = newValue }
    }
    var cutoutStatus: String {
        get { cutoutWorkspaceState.cutoutStatus }
        set { cutoutWorkspaceState.cutoutStatus = newValue }
    }
    var cutoutError: String? {
        get { cutoutWorkspaceState.cutoutError }
        set { cutoutWorkspaceState.cutoutError = newValue }
    }
    @Published var compressionMode: CompressionMode {
        didSet { UserDefaults.standard.set(compressionMode.rawValue, forKey: "compressionMode") }
    }
    @Published var compressionLevel: CompressionLevel {
        didSet { UserDefaults.standard.set(compressionLevel.rawValue, forKey: "compressionLevel") }
    }
    @Published var compressionImageFormat: ImageOutputFormat {
        didSet { UserDefaults.standard.set(compressionImageFormat.rawValue, forKey: "compressionImageFormat") }
    }
    @Published var compressionVideoCodec: VideoOutputCodec {
        didSet { UserDefaults.standard.set(compressionVideoCodec.rawValue, forKey: "compressionVideoCodec") }
    }
    @Published var compressionTargetBytes: Int {
        didSet { UserDefaults.standard.set(compressionTargetBytes, forKey: "compressionTargetBytes") }
    }
    var compressionItems: [CompressionItem] {
        get { compressionWorkspaceState.compressionItems }
        set { compressionWorkspaceState.compressionItems = newValue }
    }
    var selectedCompressionIDs: Set<CompressionItem.ID> {
        get { compressionWorkspaceState.selectedCompressionIDs }
        set { compressionWorkspaceState.selectedCompressionIDs = newValue }
    }
    var isCompressing: Bool {
        get { compressionWorkspaceState.isCompressing }
        set { compressionWorkspaceState.isCompressing = newValue }
    }
    var compressionStatus: String {
        get { compressionWorkspaceState.compressionStatus }
        set { compressionWorkspaceState.compressionStatus = newValue }
    }
    var compressionETA: TimeInterval? {
        get { compressionWorkspaceState.compressionETA }
        set { compressionWorkspaceState.compressionETA = newValue }
    }
    var compressionError: String? {
        get { compressionWorkspaceState.compressionError }
        set { compressionWorkspaceState.compressionError = newValue }
    }
    private var compressionHistorySettings = ""

    // MARK: 소리 다듬기 · 화질 올리기 · 스캔 보정 · 형식 변환 · PDF 편집

    /// Each new tool owns its own queue instead of adding another forty
    /// published properties to this class; the screens observe these directly,
    /// which also keeps a progress tick from redrawing every other screen.
    let audioCleanup = BatchToolModel(name: "AudioCleanup", idleStatus: "녹음이나 영상을 넣으면 잡음을 걷어냅니다.")
    let upscale = BatchToolModel(name: "Upscale", idleStatus: "사진을 넣으면 크고 또렷하게 만듭니다.")
    let scan = BatchToolModel(name: "Scan", idleStatus: "찍은 유인물을 넣으면 반듯한 스캔으로 만듭니다.")
    let convert = BatchToolModel(name: "Convert", idleStatus: "파일을 넣고 바꿀 형식을 고르세요.")
    let pdfEditor = PDFEditorModel()

    @Published var audioCleanupMethod: AudioCleanupMethod {
        didSet { UserDefaults.standard.set(audioCleanupMethod.rawValue, forKey: "audioCleanupMethod") }
    }
    @Published var audioCleanupStrength: AudioCleanupStrength {
        didSet { UserDefaults.standard.set(audioCleanupStrength.rawValue, forKey: "audioCleanupStrength") }
    }
    @Published var audioCleanupNormalises: Bool {
        didSet { UserDefaults.standard.set(audioCleanupNormalises, forKey: "audioCleanupNormalises") }
    }
    @Published var audioCleanupFormat: AudioOutputFormat {
        didSet { UserDefaults.standard.set(audioCleanupFormat.rawValue, forKey: "audioCleanupFormat") }
    }
    @Published var upscaleModel: UpscaleModel {
        didSet { UserDefaults.standard.set(upscaleModel.rawValue, forKey: "upscaleModel") }
    }
    @Published var upscaleFormat: UpscaleFormat {
        didSet { UserDefaults.standard.set(upscaleFormat.rawValue, forKey: "upscaleFormat") }
    }
    @Published var scanFinish: ScanFinish {
        didSet { UserDefaults.standard.set(scanFinish.rawValue, forKey: "scanFinish") }
    }
    @Published var scanResolution: ScanResolution {
        didSet { UserDefaults.standard.set(scanResolution.rawValue, forKey: "scanResolution") }
    }
    @Published var scanFormat: ScanOutputFormat {
        didSet { UserDefaults.standard.set(scanFormat.rawValue, forKey: "scanFormat") }
    }
    @Published var scanDetectsEdges: Bool {
        didSet { UserDefaults.standard.set(scanDetectsEdges, forKey: "scanDetectsEdges") }
    }
    /// Changing the family has to move the format with it: `MP3` is not a thing
    /// a picture can become, and leaving it selected would queue every file
    /// against a conversion that refuses all of them.
    @Published var conversionFamily: ConversionFamily {
        didSet {
            UserDefaults.standard.set(conversionFamily.rawValue, forKey: "conversionFamily")
            if conversionTarget.family != conversionFamily, let first = conversionFamily.targets.first {
                conversionTarget = first
            }
        }
    }
    @Published var conversionTarget: ConversionTarget {
        didSet { UserDefaults.standard.set(conversionTarget.rawValue, forKey: "conversionTarget") }
    }
    @Published var conversionQuality: Double {
        didSet { UserDefaults.standard.set(conversionQuality, forKey: "conversionQuality") }
    }

    // MARK: 자동 브리핑

    /// 밤에 스스로 한 번 돌릴 것인가. 기본은 **꺼짐** — 사람이 켜지 않은 자동 실행은
    /// 자동화가 아니라 놀라운 일이다.
    @Published var autoBriefingEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoBriefingEnabled, forKey: "autoBriefingEnabled")
            // 껐다 켜는 것은 "다시 해 보라"는 뜻이다. 지난 실패 횟수를 들고 있으면 켜 놓고도 멈춰 있다.
            autoBriefingFailures = 0
        }
    }
    /// 시간대의 시작. 끝은 여기서 `autoBriefingWindowHours` 뒤다.
    @Published var autoBriefingStartHour: Int {
        didSet { UserDefaults.standard.set(autoBriefingStartHour, forKey: "autoBriefingStartHour") }
    }
    /// 왜 지금 돌지 않는지, 또는 마지막으로 언제 돌았는지. 화면이 그대로 적는다.
    var autoBriefingStatus: String {
        get { briefingWorkspaceState.autoBriefingStatus }
        set { briefingWorkspaceState.autoBriefingStatus = newValue }
    }
    /// 자동으로 돌린 마지막 시각. 사람이 직접 누른 실행은 여기에 적히지 않는다 —
    /// 아침에 답해야 하는 질문은 "어젯밤 자동으로 돌았나"이기 때문이다.
    @Published private(set) var lastAutoBriefingAt: Date? {
        didSet { UserDefaults.standard.set(lastAutoBriefingAt?.timeIntervalSince1970 ?? 0, forKey: "lastAutoBriefingAt") }
    }
    private var autoBriefingFailures = 0
    private var autopilotTimer: Timer?
    private let sleepGuard = SleepGuard()
    /// 자동 실행이 걸어 둔 절전 방지를 이 실행이 잡고 있는가.
    private var isAutoBriefing = false

    /// 시간대의 길이. 세 시간인 이유는 사용자가 그렇게 정했기 때문이고(3시–6시), 그
    /// 길이면 조건이 맞는 밤에는 넉넉히 걸리면서 아침에 사람이 돌아오기 전에 끝난다.
    static let autoBriefingWindowHours = 3

    let audioRecorder = AudioRecorder()
    let recordingPlayer = RecordingPlayer()
    let dictation = DictationController()
    private var task: Task<Void, Never>?
    private var transcriptionTask: Task<Void, Never>?
    private var organizationTask: Task<Void, Never>?
    private var processingQueueState = ProcessingQueueState()
    private var mediaImportTask: Task<Void, Never>?
    private var cutoutTask: Task<Void, Never>?
    private var compressionTask: Task<Void, Never>?
    private var compressionEstimator = CompressionProgressEstimator()
    private var compressionETAUpdatedAt = Date.distantPast
    private var cancellables: Set<AnyCancellable> = []
    private let store = StateStore()
    private let briefingPreferencesStore = BriefingPreferencesStore()
    private let organizationPreferencesStore = TranscriptOrganizationPreferencesStore()
    private var transcriptArchive = TranscriptArchive.load()
    private var briefingStartedAt: Date?
    private var transcriptionStartedAt: Date?
    private var organizationStartedAt: Date?

    var selectedRecording: RecordingItem? { recordings.first { $0.id == selectedRecordingID } }
    var selectedTranscriptRun: TranscriptRun? {
        guard let recording = selectedRecording else { return nil }
        let runs = transcriptRuns(for: recording)
        return runs.first(where: { $0.id == selectedTranscriptRunID }) ?? runs.first
    }
    var selectedTranscript: String { selectedTranscriptRun?.text ?? "" }
    var selectedOrganizationRun: TranscriptOrganizationRun? {
        guard let transcript = selectedTranscriptRun else { return nil }
        let runs = transcriptArchive.organizations(for: transcript.id)
        return runs.first(where: { $0.id == selectedOrganizationRunID }) ?? runs.first
    }

    var activeProcessingItem: ProcessingQueueItem? {
        guard let activeProcessingItemID else { return nil }
        return processingQueue.first { $0.id == activeProcessingItemID }
    }

    var waitingProcessingItems: [ProcessingQueueItem] {
        processingQueue.filter { $0.id != activeProcessingItemID }
    }

    var progressValue: Double {
        switch phase {
        case .idle, .failed, .cancelled: return 0
        case .collecting: return 0.15
        case .classifying: return 0.45
        case .writing: return 0.75
        case .completed: return 1
        }
    }

    init() {
        let briefingPreferences = BriefingPreferencesStore().load()
        autoBriefingEnabled = UserDefaults.standard.bool(forKey: "autoBriefingEnabled")
        autoBriefingStartHour = UserDefaults.standard.object(forKey: "autoBriefingStartHour") as? Int ?? 3
        let storedAuto = UserDefaults.standard.double(forKey: "lastAutoBriefingAt")
        lastAutoBriefingAt = storedAuto > 0 ? Date(timeIntervalSince1970: storedAuto) : nil
        briefingUserInstructions = briefingPreferences.userInstructions
        briefingAcademicInstructions = briefingPreferences.academicInstructions
        briefingIgnoredPatternsText = briefingPreferences.ignoredPatterns.joined(separator: "\n")
        briefingImportantPatternsText = briefingPreferences.importantPatterns.joined(separator: "\n")
        briefingInterestPatternsText = briefingPreferences.interestPatterns.joined(separator: "\n")
        // Incremental by default: earlier items that are still open are carried
        // forward rather than collected and analysed again.
        selectedRange = CollectionRange(rawValue: UserDefaults.standard.string(forKey: "briefingRange") ?? "") ?? .sinceLastSuccess
        briefingQualityMode = BriefingQualityMode(rawValue: UserDefaults.standard.string(forKey: "briefingQualityMode") ?? "") ?? .thorough
        briefingMaxActions = max(3, UserDefaults.standard.integer(forKey: "briefingMaxActions").nonZero(or: 10))
        briefingMaxReferences = max(3, UserDefaults.standard.integer(forKey: "briefingMaxReferences").nonZero(or: 8))
        // Vision stays the default: it is instant and needs no download, and
        // most captures are plain text. 정밀 is opted into per document.
        documentMode = DocumentRecognitionMode(rawValue: UserDefaults.standard.string(forKey: "documentRecognitionMode") ?? "") ?? .vision
        // Quality is the point of the 누끼 tab, so the 2048 checkpoint is the
        // default even though it costs a one-time download.
        mattingModel = MattingModelChoice(rawValue: UserDefaults.standard.string(forKey: "mattingModel") ?? "") ?? .highResolution
        cutoutBackground = CutoutBackground(rawValue: UserDefaults.standard.string(forKey: "cutoutBackground") ?? "") ?? .transparent
        cutoutCustomColor = Self.color(fromHex: UserDefaults.standard.string(forKey: "cutoutCustomColor")) ?? .white
        compressionMode = CompressionMode(rawValue: UserDefaults.standard.string(forKey: "compressionMode") ?? "") ?? .level
        compressionLevel = CompressionLevel(rawValue: UserDefaults.standard.string(forKey: "compressionLevel") ?? "") ?? .standard
        // JPEG rather than 원본 유지: someone opening this tab wants a smaller
        // file, and keeping a PNG as a PNG barely delivers one.
        compressionImageFormat = ImageOutputFormat(rawValue: UserDefaults.standard.string(forKey: "compressionImageFormat") ?? "") ?? .jpeg
        compressionVideoCodec = VideoOutputCodec(rawValue: UserDefaults.standard.string(forKey: "compressionVideoCodec") ?? "") ?? .h264
        let savedTarget = UserDefaults.standard.integer(forKey: "compressionTargetBytes")
        compressionTargetBytes = savedTarget > 0 ? savedTarget : 1_048_576
        // The gate is the default because it needs no download and is fast
        // enough to feel free; the model is opted into per batch.
        audioCleanupMethod = AudioCleanupMethod(rawValue: UserDefaults.standard.string(forKey: "audioCleanupMethod") ?? "") ?? .gate
        audioCleanupStrength = AudioCleanupStrength(rawValue: UserDefaults.standard.string(forKey: "audioCleanupStrength") ?? "") ?? .standard
        audioCleanupNormalises = UserDefaults.standard.object(forKey: "audioCleanupNormalises") as? Bool ?? true
        audioCleanupFormat = AudioOutputFormat(rawValue: UserDefaults.standard.string(forKey: "audioCleanupFormat") ?? "") ?? .m4a
        // Two times over rather than four: it is several times faster and the
        // result looks more natural on the blurry slide photos this is for.
        upscaleModel = UpscaleModel(rawValue: UserDefaults.standard.string(forKey: "upscaleModel") ?? "") ?? .realESRGANx2
        upscaleFormat = UpscaleFormat(rawValue: UserDefaults.standard.string(forKey: "upscaleFormat") ?? "") ?? .png
        scanFinish = ScanFinish(rawValue: UserDefaults.standard.string(forKey: "scanFinish") ?? "") ?? .bright
        scanResolution = ScanResolution(rawValue: UserDefaults.standard.string(forKey: "scanResolution") ?? "") ?? .standard
        scanFormat = ScanOutputFormat(rawValue: UserDefaults.standard.string(forKey: "scanFormat") ?? "") ?? .pdf
        scanDetectsEdges = UserDefaults.standard.object(forKey: "scanDetectsEdges") as? Bool ?? true
        let savedFamily = ConversionFamily(rawValue: UserDefaults.standard.string(forKey: "conversionFamily") ?? "") ?? .image
        conversionFamily = savedFamily
        let savedConversion = ConversionTarget(rawValue: UserDefaults.standard.string(forKey: "conversionTarget") ?? "")
        conversionTarget = savedConversion?.family == savedFamily ? savedConversion! : (savedFamily.targets.first ?? .jpeg)
        let savedQuality = UserDefaults.standard.double(forKey: "conversionQuality")
        conversionQuality = savedQuality > 0 ? savedQuality : 0.9
        let savedASR = UserDefaults.standard.string(forKey: "asrModelChoice")
        // 한국어 FLEURS에서 0.6B 8-bit보다 CER가 약 22% 낮고, 이 Mac의
        // 실측 처리 시간도 2배 안쪽이라 새 설치의 정확도 우선 기본값으로 쓴다.
        // 이미 직접 고른 값은 그대로 존중한다.
        asrModel = savedASR.flatMap(ASRModelChoice.init(rawValue:)) ?? .qwen17B
        let savedDiarization = UserDefaults.standard.string(forKey: "diarizationChoice")
        diarization = savedDiarization.flatMap(DiarizationChoice.init(rawValue:)) ?? .disabled
        transcriptionTimestampMode = UserDefaults.standard.string(forKey: "transcriptionTimestampMode").flatMap(TranscriptionTimestampMode.init(rawValue:)) ?? .none
        transcriptionLanguage = UserDefaults.standard.string(forKey: "transcriptionLanguage").flatMap(TranscriptionLanguage.init(rawValue:)) ?? .korean
        let organizationPreferences = TranscriptOrganizationPreferencesStore().load()
        automaticallyOrganizeTranscripts = organizationPreferences.automaticallyOrganize
        organizationKind = organizationPreferences.defaultKind
        organizationDetailLevel = organizationPreferences.detail
        lectureOrganizationPrompt = organizationPreferences.lecturePrompt
        meetingOrganizationPrompt = organizationPreferences.meetingPrompt
        generalOrganizationPrompt = organizationPreferences.generalPrompt
        summaryModel = organizationPreferences.model
        // The most recent briefing is whatever the archive holds, which is now
        // the real thing rather than a stub built around a Notion link.
        lastBriefing = briefingArchive.days.first
        refreshRecordings()
        // 전사 보관함을 읽지 못했으면 저장은 이미 막혀 있다. 첫 저장 시도를 기다리지
        // 않고 시작할 때 바로 말한다.
        if let issue = transcriptArchive.loadIssue { transcriptionError = issue }
        dictation.isOtherWorkRunning = { [weak self] in
            guard let self else { return false }
            return self.isTranscribing || self.isOrganizingTranscript
        }
        dictation.activate()
        // Dictation is its own observable object; forward its changes so the menu
        // bar icon and overview reflect it without duplicating the state here.
        // And the archive: 보관함 and 개요 both read it through the controller, so
        // without this a ticked checkbox would not re-sort its own list until
        // something else happened to redraw the screen.
        briefingArchive.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &cancellables)
        // 보관함에서 규칙 제안을 받아들이면 분류 기준 파일이 바뀐다. 설정 창이 들고 있는
        // 사본을 다시 읽지 않으면, 거기서 다음에 `저장`을 누르는 순간 방금 굳힌 규칙이
        // 낡은 사본에 덮여 사라진다.
        briefingArchive.didChangePreferences = { [weak self] in self?.reloadBriefingPreferences() }
        startAutopilot()
        // 뚜껑을 닫거나 마이크가 사라져서 녹음이 스스로 끝났을 때. 녹음기는 파일을 닫는
        // 데까지가 자기 일이고, 보관함에 넣고 화면에 적는 것은 이쪽 일이다.
        audioRecorder.onUnattendedStop = { [weak self] url, message in
            self?.recordingEndedOnItsOwn(url, message)
        }
    }

    // MARK: - 자동 브리핑

    /// 1분에 한 번, 지금 돌아도 되는지 본다.
    ///
    /// 1분인 이유는 이 검사가 거의 공짜이기 때문이다 — 전원 상태와 유휴 시간을 읽는 것이
    /// 전부다. 더 드물게 보면 조건이 맞는 짧은 창을 놓치고, 더 자주 볼 이유는 없다.
    private func startAutopilot() {
        updateAutoBriefingStatus()
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.autopilotTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        autopilotTimer = timer
    }

    private func autopilotConditions(now: Date = Date()) -> BriefingAutopilot.Conditions {
        BriefingAutopilot.Conditions(
            isEnabled: autoBriefingEnabled,
            now: now,
            startHour: autoBriefingStartHour,
            windowHours: Self.autoBriefingWindowHours,
            isOnPower: BriefingAutopilot.isOnPower,
            isLidClosed: LidState.isClosed,
            idleSeconds: BriefingAutopilot.idleSeconds,
            busyWith: currentWorkName,
            lastAttemptAt: lastAutoBriefingAt,
            consecutiveFailures: autoBriefingFailures
        )
    }

    /// 지금 이 Mac이 하고 있는 무거운 일. 자동 실행은 그 위에 얹지 않는다.
    ///
    /// 녹음과 받아쓰기까지 세는 이유는, 로컬 모델이 GPU를 통째로 쓰는 동안 마이크가
    /// 도는 것을 굳이 겹치게 할 이유가 없기 때문이다.
    private var currentWorkName: String? {
        if isRunning { return "브리핑" }
        if isTranscribing { return "전사" }
        if isOrganizingTranscript { return "AI 정리" }
        if audioRecorder.isRecording { return "녹음" }
        if dictation.isRecording || dictation.isTranscribing { return "받아쓰기" }
        if isRecognizingDocument { return "문서 인식" }
        if briefingArchive.isReanalyzing { return "다시 분석" }
        if briefingArchive.isExporting { return "Notion 내보내기" }
        return nil
    }

    private func autopilotTick() {
        guard !isAutoBriefing else { return }
        let conditions = autopilotConditions()
        guard BriefingAutopilot.blocker(conditions) == nil else {
            updateAutoBriefingStatus(conditions)
            return
        }
        runBriefingAutomatically()
    }

    private func updateAutoBriefingStatus(_ conditions: BriefingAutopilot.Conditions? = nil) {
        let conditions = conditions ?? autopilotConditions()
        guard let blocker = BriefingAutopilot.blocker(conditions) else {
            autoBriefingStatus = "조건이 맞습니다 · 곧 시작합니다"
            return
        }
        // 마지막으로 자동 실행한 시각은 막힌 이유와 함께 남긴다. "왜 지금 안 도는가"와
        // "마지막으로 언제 돌았는가"는 아침에 둘 다 궁금한 것이다.
        var line = blocker.reason
        if case .disabled = blocker {} else if let last = lastAutoBriefingAt {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "ko_KR")
            formatter.dateFormat = "M월 d일 HH:mm"
            line += " · 마지막 자동 실행 \(formatter.string(from: last))"
        }
        autoBriefingStatus = line
    }

    /// 사람이 없는 동안 도는 실행. 도는 내내 유휴 절전을 막아 두고, 끝나면 놓는다.
    private func runBriefingAutomatically() {
        isAutoBriefing = true
        lastAutoBriefingAt = Date()
        sleepGuard.hold("서울대 로컬 에이전트 · 자동 브리핑")
        autoBriefingStatus = "자동 실행 중입니다"
        startBriefing()
        // `startBriefing`이 만든 작업이 끝나는 것을 기다린다. 브리핑 모델이 상태를
        // 직접 알려 주지 않으므로 `isRunning`이 내려가는 것을 본다.
        Task { [weak self] in
            while let self, self.isRunning {
                try? await Task.sleep(for: .seconds(2))
            }
            guard let self else { return }
            self.sleepGuard.release()
            self.isAutoBriefing = false
            // 실패가 이어지면 그만둔다. 밤새 같은 실패를 반복하는 것은 고치는 데 도움이
            // 되지 않고 배터리와 열만 쓴다.
            if self.phase == .failed {
                self.autoBriefingFailures += 1
            } else {
                self.autoBriefingFailures = 0
            }
            self.updateAutoBriefingStatus()
        }
    }

    /// 파일에 있는 분류 기준을 화면의 사본으로 다시 읽는다.
    func reloadBriefingPreferences() {
        let preferences = briefingPreferencesStore.load()
        briefingUserInstructions = preferences.userInstructions
        briefingAcademicInstructions = preferences.academicInstructions
        briefingIgnoredPatternsText = preferences.ignoredPatterns.joined(separator: "\n")
        briefingImportantPatternsText = preferences.importantPatterns.joined(separator: "\n")
        briefingInterestPatternsText = preferences.interestPatterns.joined(separator: "\n")
    }

    func saveBriefingPreferences() {
        do {
            try briefingPreferencesStore.save(BriefingPreferences(
                userInstructions: briefingUserInstructions,
                academicInstructions: briefingAcademicInstructions,
                ignoredPatterns: .preferenceLines(briefingIgnoredPatternsText),
                importantPatterns: .preferenceLines(briefingImportantPatternsText),
                interestPatterns: .preferenceLines(briefingInterestPatternsText)
            ))
            // Some of these rules are applied when a briefing is shown, not when
            // it is written, so the archive can answer to the new ones at once.
            briefingArchive.reload()
            briefingPreferencesStatus = "저장했습니다. 보관함에 바로 반영되고, 나머지는 다음 실행부터 적용됩니다."
        } catch { briefingPreferencesStatus = error.localizedDescription }
    }

    func resetBriefingPreferences() {
        briefingUserInstructions = BriefingPreferences.defaultInstructions
        briefingAcademicInstructions = BriefingPreferences.defaultAcademicInstructions
        briefingIgnoredPatternsText = ""
        briefingImportantPatternsText = ""
        briefingInterestPatternsText = BriefingPreferences.defaultInterests.joined(separator: "\n")
        saveBriefingPreferences()
    }

    /// Full access now, not read-only: the 보관함 turns an item into an event.
    /// Everything written goes into the app's own 서울대 로컬 에이전트 calendar,
    /// so granting this cannot change an appointment the user already had.
    func requestCalendarAccess() {
        Task { [weak self] in
            do {
                try await CalendarWriter.requestEventAccess()
                await MainActor.run {
                    self?.calendarAuthorizationStatus = CalendarIntegration.authorizationDescription
                    self?.briefingPreferencesStatus = "캘린더 권한을 허용했습니다. 앞으로 14일 일정을 읽고, 보관함에서 고른 항목만 '\(AgentCalendar.title)' 캘린더에 넣습니다."
                    self?.refreshToday()
                }
            } catch {
                await MainActor.run {
                    self?.calendarAuthorizationStatus = CalendarIntegration.authorizationDescription
                    self?.briefingPreferencesStatus = error.localizedDescription
                }
            }
        }
    }

    func requestReminderAccess() {
        Task { [weak self] in
            do {
                try await CalendarWriter.requestReminderAccess()
                await MainActor.run {
                    self?.reminderAuthorizationStatus = CalendarIntegration.reminderAuthorizationDescription
                    self?.briefingPreferencesStatus = "미리 알림 권한을 허용했습니다. 보관함에서 고른 항목을 '\(AgentCalendar.title)' 목록에 넣습니다."
                }
            } catch {
                await MainActor.run {
                    self?.reminderAuthorizationStatus = CalendarIntegration.reminderAuthorizationDescription
                    self?.briefingPreferencesStatus = error.localizedDescription
                }
            }
        }
    }

    func saveOrganizationPreferences() {
        do {
            try organizationPreferencesStore.save(.init(
                automaticallyOrganize: automaticallyOrganizeTranscripts,
                defaultKind: organizationKind,
                detail: organizationDetailLevel,
                lecturePrompt: lectureOrganizationPrompt,
                meetingPrompt: meetingOrganizationPrompt,
                generalPrompt: generalOrganizationPrompt,
                model: summaryModel
            ))
            organizationPreferencesStatus = "저장했습니다. 다음 AI 정리부터 적용됩니다."
        } catch { organizationPreferencesStatus = error.localizedDescription }
    }

    func resetOrganizationPrompts() {
        lectureOrganizationPrompt = TranscriptOrganizationPreferences.defaultLecturePrompt
        meetingOrganizationPrompt = TranscriptOrganizationPreferences.defaultMeetingPrompt
        generalOrganizationPrompt = TranscriptOrganizationPreferences.defaultGeneralPrompt
        saveOrganizationPreferences()
    }

    func startBriefing(retryFailedOnly: Bool = false) {
        guard !isRunning else { return }
        // 보관함이 `state.json`을 고치는 중에는 시작하지 않는다. 실행은 끝날 때 같은 파일을
        // 쓰므로, 겹치면 둘 중 하나의 결과가 다른 하나에 덮인다.
        if briefingArchive.isReanalyzing || briefingArchive.isExporting {
            detail = briefingArchive.isReanalyzing
                ? "보관함에서 다시 분석하는 중입니다. 끝난 뒤에 시작해 주세요."
                : "Notion으로 내보내는 중입니다. 끝난 뒤에 시작해 주세요."
            return
        }
        isRunning = true
        briefingStartedAt = Date()
        briefingETA = selectedRange.days.map { TimeInterval(max(300, $0 * 150)) } ?? 600
        phase = .collecting
        errorMessage = nil
        task = Task { [weak self] in
            guard let self else { return }
            do {
                var service = BriefingService()
                if retryFailedOnly {
                    let pending = (try? HarvestRecoveryStore().load()) ?? []
                    let failed = Set(SourceName.ordered.filter { source in briefingHealth.failures.contains { $0.hasPrefix(source) } })
                    service.onlySources = failed.union(pending.map(\.sourceName))
                    if service.onlySources?.isEmpty == true { service.onlySources = nil }
                }
                let briefing = try await service.run(range: retryFailedOnly ? .sinceLastSuccess : selectedRange) { [weak self] phase, detail, pendingItemCount in
                    await MainActor.run {
                        self?.phase = phase
                        self?.detail = detail
                        self?.updateBriefingETA(phase: phase, detail: detail, pendingItemCount: pendingItemCount)
                    }
                }
                phase = .completed
                // 멈춘 자동 실행은 "한 번 직접 돌려 보라"고 말한다. 직접 돌린 실행이 성공했는데도
                // 실패 횟수가 남아 있으면, 그 말대로 해도 앱을 다시 켤 때까지 밤에 돌지 않았다.
                autoBriefingFailures = 0
                // A run where Gmail failed and iMessage answered used to end on
                // the word 완료 and nothing else, with the reason buried in a
                // caption below thirty rows in another screen. Partial success is
                // still success, but it has to say what it missed.
                detail = briefing.failures.isEmpty
                    ? "브리핑 보관함에 저장했고 모델을 언로드했습니다."
                    : "브리핑 보관함에 저장했지만 \(briefing.failures.count)개 소스에 문제가 있었습니다. 아래를 확인해 주세요."
                lastBriefing = briefing
                briefingArchive.reload()
                briefingHealth = BriefingHealth.load()
                briefingETA = 0
            } catch AgentError.cancelled {
                phase = .cancelled
                detail = "작업을 중지하고 로컬 모델을 해제했습니다."
                briefingHealth = BriefingHealth.load()
            } catch {
                phase = .failed
                errorMessage = error.localizedDescription
                detail = "원본 서비스는 변경하지 않았습니다."
                briefingHealth = BriefingHealth.load()
            }
            isRunning = false
            task = nil
        }
    }

    private func updateBriefingETA(phase: RunPhase, detail: String, pendingItemCount: Int?) {
        let elapsed = Date().timeIntervalSince(briefingStartedAt ?? Date())
        switch phase {
        case .collecting:
            // The service reports the real number of items it is about to classify,
            // so the estimate no longer depends on the wording of a progress line.
            if let count = pendingItemCount {
                // Measured end to end (분류 + 한국어 편집) on the MoE model: 3.5s and
                // 3.8s per item on short items. Doubled for real message bodies,
                // which are up to 1,200 characters and cost more prefill.
                let perItem = briefingQualityMode == .thorough ? 6.0 : 6.5
                briefingETA = count == 0 ? 30 : max(60, Double(count) * perItem - elapsed)
            }
        case .classifying:
            briefingETA = max(45, (briefingETA ?? 300) - 15)
        case .writing:
            briefingETA = detail.contains("4/4") ? 10 : 45
        case .completed: briefingETA = 0
        default: break
        }
    }

    var briefingETAString: String {
        guard let eta = briefingETA, isRunning else { return "" }
        let minutes = max(1, Int(ceil(eta / 60)))
        return "예상 남은 시간 약 \(minutes)분"
    }

    func stopBriefing() {
        guard isRunning else { return }
        detail = "중단 요청 중 · 로컬 모델을 안전하게 해제하고 있습니다."
        task?.cancel()
    }

    func stopTranscription() {
        guard isTranscribing else { return }
        transcriptionDetail = "전사 중단 요청 중 · 음성 인식 프로세스를 종료하고 있습니다."
        // Cancelling the task terminates its own runner: `ProcessRunner` sends SIGTERM,
        // then SIGKILL after two seconds. A kill by script name also hit a 받아쓰기
        // runner holding the model while this job was still waiting its turn.
        transcriptionTask?.cancel()
    }

    private var runningOrganizationModel: String?

    func stopTranscriptOrganization() {
        guard isOrganizingTranscript else { return }
        organizationDetail = GoogleAIStudio.isRemote(runningOrganizationModel ?? summaryModel)
            ? "AI 정리 중단 요청 중 · Google AI Studio 요청을 끊고 있습니다."
            : "AI 정리 중단 요청 중 · 로컬 모델을 안전하게 해제하고 있습니다."
        organizationTask?.cancel()
    }

    func refreshToday() {
        todayEvents = CalendarSource().today()
        briefingArchive.reload()
    }

    /// Used to open the Notion page in a browser. The result lives in the app
    /// now, so this goes to the screen that shows it.
    func openLatestResult() {
        briefingArchive.reload()
        if let latest = briefingArchive.days.first { briefingArchive.selectedDateKey = latest.dateKey }
        section = .archive
    }

    func cancelProcessingItem(_ id: UUID) {
        if id == activeProcessingItemID {
            switch activeProcessingItem?.kind {
            case .transcription: stopTranscription()
            case .organization: stopTranscriptOrganization()
            case nil: break
            }
            return
        }
        processingQueueState.remove(id)
        processingQueue = processingQueueState.items
    }

    func clearWaitingProcessingItems() {
        let activeID = activeProcessingItemID
        processingQueueState.clearWaiting(activeID: activeID)
        processingQueue = processingQueueState.items
    }

    private func startNextProcessingItemIfNeeded() {
        // Only one local model job runs at a time. Anything queued while a job is
        // still finishing stays queued and is picked up by the next completion,
        // instead of being discarded to make room.
        guard !isTranscribing, !isOrganizingTranscript else { return }
        guard let work = processingQueueState.next(activeID: activeProcessingItemID) else { return }
        activeProcessingItemID = work.id
        switch work.payload {
        case .transcription(let payload): startTranscription(payload)
        case .organization(let payload): startOrganization(payload)
        }
    }

    private func finishActiveProcessingItem() {
        if let id = activeProcessingItemID {
            processingQueueState.remove(id)
            processingQueue = processingQueueState.items
            activeProcessingItemID = nil
        }
        startNextProcessingItemIfNeeded()
    }

    func transcribe(fileURL: URL) {
        // Capturing audio and running the ASR model are independent — the mic feeds
        // AVFoundation while the model runs in its own process — so the two overlap
        // freely. The one file that cannot be queued is the take still being written.
        guard fileURL.standardizedFileURL.path != audioRecorder.currentFileURL?.standardizedFileURL.path else {
            transcriptionError = "지금 녹음 중인 파일입니다. 녹음을 중지한 뒤 전사해 주세요."
            return
        }
        if MediaImporter.isVideo(fileURL) {
            importLocalVideo(fileURL)
            return
        }
        enqueueTranscription(ensureRecording(for: fileURL))
    }

    // MARK: - 영상 가져오기

    func importMediaFromURL() {
        let address = mediaURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty, !isImportingMedia else { return }
        guard MediaImporter.looksLikeMediaURL(address) else {
            mediaImportError = "http 또는 https로 시작하는 영상 주소를 입력해 주세요."
            return
        }
        runMediaImport(startingWith: "1/3 · 영상 정보를 확인하고 있습니다.") { importer, progress in
            try await importer.importRemoteVideo(address, progress: progress)
        } onSuccess: { [weak self] in
            self?.mediaURLText = ""
        }
    }

    private func importLocalVideo(_ url: URL) {
        runMediaImport(startingWith: "영상에서 오디오를 추출하고 있습니다.") { importer, progress in
            try await importer.importLocalVideo(url, progress: progress)
        } onSuccess: { }
    }

    private func runMediaImport(
        startingWith status: String,
        operation: @escaping @Sendable (MediaImporter, @escaping @Sendable (String) async -> Void) async throws -> MediaImporter.ImportedMedia,
        onSuccess: @escaping @MainActor () -> Void
    ) {
        guard !isImportingMedia else {
            mediaImportError = "이미 영상을 가져오는 중입니다. 끝난 뒤에 다시 시도해 주세요."
            return
        }
        isImportingMedia = true
        mediaImportError = nil
        mediaImportStatus = status
        mediaImportTask = Task { [weak self] in
            guard let self else { return }
            do {
                let media = try await operation(MediaImporter()) { [weak self] detail in
                    await MainActor.run { self?.mediaImportStatus = detail }
                }
                onSuccess()
                self.registerImportedMedia(media)
            } catch is CancellationError {
                self.mediaImportStatus = "영상 가져오기를 중단했습니다."
            } catch {
                self.mediaImportError = error.localizedDescription
                self.mediaImportStatus = ""
            }
            self.isImportingMedia = false
            self.mediaImportTask = nil
        }
    }

    /// The extracted audio lands in the app's own recordings folder, so it becomes
    /// an ordinary library item rather than a separately tracked external file.
    private func registerImportedMedia(_ media: MediaImporter.ImportedMedia) {
        let item = RecordingItem(
            id: "app:\(media.url.path)", source: .app,
            title: media.url.deletingPathExtension().lastPathComponent, url: media.url,
            date: Date(), duration: (try? AVAudioPlayer(contentsOf: media.url).duration) ?? 0,
            isLocallyAvailable: true
        )
        recordings.removeAll { $0.id == item.id }
        recordings.insert(item, at: 0)
        selectedRecordingID = item.id
        mediaImportStatus = "‘\(item.title)’을 보관함에 추가하고 전사 대기열에 넣었습니다."
        enqueueTranscription(item)
        refreshRecordings()
    }

    func stopMediaImport() {
        guard isImportingMedia else { return }
        mediaImportStatus = "영상 가져오기를 중단하는 중"
        mediaImportTask?.cancel()
    }

    // MARK: - 문서 인식

    func recognizeDocument(fileURL: URL, removingSourceAfterwards: Bool = false) {
        documentRecognition.recognizeDocument(fileURL: fileURL, removingSourceAfterwards: removingSourceAfterwards, mode: documentMode)
    }
    func captureScreenAndRecognize() { documentRecognition.captureScreenAndRecognize(mode: documentMode) }
    func stopDocumentRecognition() { documentRecognition.stopDocumentRecognition() }
    func copyRecognizedText() { documentRecognition.copyRecognizedText() }
    func copyRecognizedNote() { documentRecognition.copyRecognizedNote() }
    func saveRecognizedText() { documentRecognition.saveRecognizedText() }

    // MARK: - 누끼 따기

    /// Photos are processed one after another rather than concurrently: a single
    /// resident model is the whole point, and running two 2048² passes at once
    /// would only make both slower.
    func removeBackground(fileURLs: [URL]) {
        // Dropping onto a busy tab used to do nothing at all, with the drop well
        // still lighting up as though it had been accepted.
        guard !isRemovingBackground else {
            cutoutError = "누끼를 따는 중입니다. 끝나거나 중단한 뒤에 넣어 주세요."
            return
        }
        let (sources, truncated) = ToolWorkspace.expand(fileURLs, accepting: BackgroundRemovalService.supportedExtensions)
        guard !sources.isEmpty else {
            cutoutError = "이미지 파일만 누끼를 딸 수 있습니다."
            return
        }
        cutoutError = truncated ? "한 번에 500개까지만 처리합니다. 나머지는 다시 넣어 주세요." : ToolWorkspace.rejectionMessage(fileURLs, accepting: BackgroundRemovalService.supportedExtensions)
        // A new batch replaces the old one, so say what was thrown away. Losing a
        // dozen finished cutouts to a stray drop, silently, is the worst case here.
        cutoutItems = sources.map { CutoutItem(source: $0) }
        selectedCutoutIDs.removeAll()
        isRemovingBackground = true
        let model = mattingModel
        let opening = sources.count == 1 ? "배경을 지우고 있습니다." : "\(sources.count)장을 순서대로 처리하고 있습니다."
        cutoutStatus = opening + " 이전 결과는 지난 내역에서 볼 수 있습니다."
        cutoutTask = Task { [weak self] in
            guard let self else { return }
            let service = BackgroundRemovalService()
            var succeeded = 0
            var cancelled = false
            for (index, source) in sources.enumerated() {
                if Task.isCancelled { cancelled = true; break }
                let identifier = self.cutoutItems[index].id
                self.updateCutout(at: index) { $0.state = .working("준비 중") }
                let started = Date()
                do {
                    let output = try await service.removeBackground(from: source, model: model) { [weak self] detail in
                        Task { @MainActor [weak self] in
                            guard let self, self.cutoutItems.indices.contains(index), self.cutoutItems[index].id == identifier else { return }
                            self.updateCutout(at: index) {
                                if case .working = $0.state { $0.state = .working(detail) }
                            }
                        }
                    }
                    self.updateCutout(at: index) {
                        $0.output = output
                        $0.state = .done(milliseconds: Int(Date().timeIntervalSince(started) * 1000))
                    }
                    succeeded += 1
                } catch is CancellationError {
                    self.updateCutout(at: index) { $0.state = .failed("중단했습니다.") }
                    cancelled = true
                    break
                } catch {
                    self.updateCutout(at: index) { $0.state = .failed(error.localizedDescription) }
                }
            }
            if cancelled {
                self.cutoutStatus = "누끼 따기를 중단했습니다."
            } else if succeeded == sources.count {
                self.cutoutStatus = "\(succeeded)장 완료했습니다."
            } else {
                self.cutoutStatus = "\(succeeded)/\(sources.count)장 완료했습니다."
            }
            self.isRemovingBackground = false
            self.cutoutTask = nil
            // 시작도 못 한 사진은 기록할 것이 없고, 중단은 실패가 아니다. 예전에는 둘 다
            // 실패로 남아 `실패만`을 채웠고, 상태를 `failed("…")` 꼴 그대로 적었다.
            var entries: [ToolHistoryEntry] = []
            for index in self.cutoutItems.indices {
                var neverStarted = false
                if !self.cutoutItems[index].isFinished, self.cutoutItems[index].output == nil, cancelled,
                   case .waiting = self.cutoutItems[index].state {
                    self.updateCutout(at: index) { $0.state = .failed("중단했습니다.") }
                    neverStarted = true
                }
                guard !neverStarted else { continue }
                let item = self.cutoutItems[index]
                let detail: String
                var wasCancelled: Bool? = nil
                switch item.state {
                case .done: detail = "배경 제거 완료 · 투명 원본"
                case .failed(let message):
                    detail = message
                    if cancelled, message == "중단했습니다." { wasCancelled = true }
                case .working(let message): detail = message
                case .waiting: detail = "대기 중"
                }
                entries.append(.init(id: item.id, tool: "Cutout", source: item.source, output: item.output,
                    saveName: Self.cutoutFileName(for: item), settings: model.title + " · 투명 PNG",
                    detail: detail, succeeded: item.isFinished, cancelled: wasCancelled))
            }
            ToolHistory.shared.record(entries)
        }
    }

    /// The 용량 줄이기 tab has had this since it shipped; the 누끼 tab was the odd
    /// one out, with no way to put the grid back to empty.
    func clearCutouts() {
        guard !isRemovingBackground else { return }
        cutoutItems = []
        selectedCutoutIDs.removeAll()
        cutoutError = nil
        cutoutStatus = "사진을 드롭하면 배경을 지운 PNG를 만듭니다."
    }

    func stopBackgroundRemoval() {
        guard isRemovingBackground else { return }
        cutoutStatus = "누끼 따기를 중단하는 중"
        cutoutTask?.cancel()
    }

    private func updateCutout(at index: Int, _ change: (inout CutoutItem) -> Void) {
        guard cutoutItems.indices.contains(index) else { return }
        change(&cutoutItems[index])
    }

    /// The background colour is applied here, not in the runner, so switching
    /// between 투명/흰색/직접 선택 is instant and never re-runs the model.
    func cutoutPNG(_ item: CutoutItem) -> Data? {
        guard let output = item.output, let image = CutoutComposer.load(output) else { return nil }
        // Full resolution: the card and the editor both work on a downscaled copy,
        // but what leaves the app is the original with the same crop applied.
        return CutoutComposer.pngData(from: item.edit.apply(to: image), background: cutoutBackgroundColor)
    }

    /// The editor hands its result back here so every export path — copy, save,
    /// save-all — picks it up from the one place the item lives.
    func updateCutoutEdit(_ id: CutoutItem.ID, to edit: PhotoEdit) {
        guard let index = cutoutItems.firstIndex(where: { $0.id == id }) else { return }
        cutoutItems[index].edit = edit
        cutoutStatus = edit.isIdentity
            ? "편집을 되돌렸습니다: \(cutoutItems[index].source.lastPathComponent)"
            : "편집을 적용했습니다: \(edit.summary ?? "")"
    }

    func updateCompressionEdit(_ id: CompressionItem.ID, to edit: PhotoEdit) {
        guard let index = compressionItems.firstIndex(where: { $0.id == id }) else { return }
        guard compressionItems[index].edit != edit else { return }
        compressionItems[index].edit = edit
        // A finished card would otherwise keep showing the result of the previous
        // framing while claiming the edit was applied. Back to waiting says plainly
        // that this one is going to be made again.
        if compressionItems[index].isFinished {
            compressionItems[index].state = .waiting
            compressionItems[index].output = nil
            compressionItems[index].compressedBytes = nil
            compressionItems[index].outputDetail = nil
        }
        compressionStatus = edit.isIdentity
            ? "편집을 되돌렸습니다. 줄이기를 다시 실행하면 반영됩니다."
            : "편집을 적용했습니다: \(edit.summary ?? "") · 줄이기를 다시 실행하면 반영됩니다"
    }

    var cutoutBackgroundColor: CGColor? {
        cutoutBackground.color(custom: cutoutCustomColorComponents)
    }

    /// Plain values rather than a `CGColor`, so a background thread can build
    /// the colour itself instead of having one handed across.
    var cutoutCustomColorComponents: CutoutBackground.Color? {
        Self.components(of: cutoutCustomColor)
    }

    func copyCutout(_ item: CutoutItem) {
        guard let data = cutoutPNG(item) else {
            cutoutError = "결과 이미지를 읽지 못했습니다."
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(data, forType: .png)
        cutoutStatus = "클립보드에 복사했습니다: \(item.source.lastPathComponent)"
    }

    func saveCutout(_ item: CutoutItem) {
        guard let data = cutoutPNG(item) else {
            cutoutError = "결과 이미지를 읽지 못했습니다."
            return
        }
        let panel = NSSavePanel()
        panel.title = "누끼 이미지 저장"
        panel.nameFieldStringValue = Self.cutoutFileName(for: item)
        panel.allowedContentTypes = [.png]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try data.write(to: url, options: .atomic)
            ToolHistory.shared.markSaved(id: item.id, at: url)
            cutoutStatus = "저장했습니다: \(url.lastPathComponent)"
        } catch {
            cutoutError = "저장하지 못했습니다: \(error.localizedDescription)"
        }
    }

    func saveAllCutouts() {
        saveCutouts(cutoutItems.filter(\.isFinished), title: "누끼 이미지를 저장할 폴더 선택")
    }

    func saveSelectedCutouts() {
        saveCutouts(cutoutItems.filter { selectedCutoutIDs.contains($0.id) && $0.isFinished }, title: "선택한 누끼 이미지를 저장할 폴더 선택")
    }

    private func saveCutouts(_ finished: [CutoutItem], title: String) {
        guard !finished.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "저장"
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        var saved = 0
        for item in finished {
            guard let data = cutoutPNG(item) else { continue }
            // Two photos from different folders can share a name, and writing
            // straight to it silently replaced the first cutout with the second.
            let target = CompressionWorkspace.uniqueURL(in: directory, name: Self.cutoutFileName(for: item))
            do {
                try data.write(to: target, options: .atomic)
                ToolHistory.shared.markSaved(id: item.id, at: target)
                saved += 1
            } catch {
                cutoutError = "저장하지 못했습니다: \(error.localizedDescription)"
            }
        }
        cutoutStatus = "\(saved)장을 저장했습니다: \(directory.lastPathComponent)"
        NSWorkspace.shared.activateFileViewerSelecting([directory])
    }

    func toggleCutoutSelection(_ id: CutoutItem.ID) {
        if selectedCutoutIDs.contains(id) { selectedCutoutIDs.remove(id) } else { selectedCutoutIDs.insert(id) }
    }

    func selectAllCutouts() { selectedCutoutIDs = Set(cutoutItems.filter(\.isFinished).map(\.id)) }

    func deleteSelectedCutouts() {
        guard !isRemovingBackground, !selectedCutoutIDs.isEmpty else { return }
        let removing = cutoutItems.filter { selectedCutoutIDs.contains($0.id) }
        for output in removing.compactMap(\.output) { try? FileManager.default.removeItem(at: output) }
        cutoutItems.removeAll { selectedCutoutIDs.contains($0.id) }
        let count = removing.count
        selectedCutoutIDs.removeAll()
        cutoutStatus = "선택한 \(count)개 결과를 삭제했습니다. 원본은 그대로입니다."
    }

    private static func cutoutFileName(for item: CutoutItem) -> String {
        "\(item.source.deletingPathExtension().lastPathComponent)-누끼.png"
    }

    // MARK: - 용량 줄이기

    var compressionRequest: CompressionRequest {
        CompressionRequest(
            mode: compressionMode,
            level: compressionLevel,
            targetBytes: compressionTargetBytes,
            imageFormat: compressionImageFormat,
            videoCodec: compressionVideoCodec
        )
    }

    var compressionETAString: String {
        guard isCompressing, let compressionETA else { return "" }
        return CompressionProgressEstimator.text(compressionETA)
    }

    var compressionProgressValue: Double {
        guard !compressionItems.isEmpty else { return 0 }
        let settled = compressionItems.filter { $0.isFinished || $0.isFailed }.count
        let running = compressionItems.reduce(0.0) { total, item in
            if case .working(let fraction) = item.state { return total + fraction }
            return total
        }
        return min(1, (Double(settled) + running) / Double(compressionItems.count))
    }

    var compressionCountText: String {
        let settled = compressionItems.filter { $0.isFinished || $0.isFailed }.count
        return "\(settled)/\(compressionItems.count)개"
    }

    /// The running tally that makes the tab worth opening: what went in against
    /// what came out, over everything finished so far.
    var compressionSavingsText: String {
        let finished = compressionItems.filter(\.isFinished)
        guard !finished.isEmpty else { return "" }
        let before = finished.reduce(0) { $0 + $1.originalBytes }
        let after = finished.reduce(0) { $0 + ($1.compressedBytes ?? $1.originalBytes) }
        guard before > 0 else { return "" }
        let saved = Int(((1 - Double(after) / Double(before)) * 100).rounded())
        return "총 \(CompressionFormat.bytes(before)) → \(CompressionFormat.bytes(after)) (−\(saved)%)"
    }

    var lastCompressionSaveFolder: URL? {
        get {
            UserDefaults.standard.string(forKey: "compressionSaveFolder").map { URL(fileURLWithPath: $0) }
        }
        set {
            UserDefaults.standard.set(newValue?.path, forKey: "compressionSaveFolder")
        }
    }

    static func compressor(for kind: CompressionKind) -> any FileCompressor {
        switch kind {
        case .image: ImageCompressor()
        case .pdf: PDFCompressor()
        case .video: VideoCompressor()
        }
    }

    private static func outputExtension(for item: CompressionItem, request: CompressionRequest) -> String {
        switch item.kind {
        case .image: ImageOutputFormat.resolved(request.imageFormat, for: item.source).fileExtension
        case .pdf: "pdf"
        case .video: "mp4"
        }
    }

    // MARK: 배치 실행

    func compress(fileURLs: [URL]) {
        guard !isCompressing else {
            compressionError = "용량을 줄이는 중입니다. 끝나거나 중단한 뒤에 넣어 주세요."
            return
        }
        let (files, truncated) = CompressionWorkspace.expand(fileURLs)
        guard !files.isEmpty else {
            compressionError = "사진·PDF·영상 파일만 압축할 수 있습니다."
            return
        }
        compressionError = truncated ? "한 번에 500개까지만 처리합니다. 나머지는 다시 넣어 주세요." : ToolWorkspace.rejectionMessage(fileURLs, accepting: CompressionKind.imageExtensions.union(["pdf"]).union(MediaImporter.videoExtensions))
        compressionItems = files.map {
            CompressionItem(
                source: $0,
                kind: CompressionKind.of($0) ?? .image,
                originalBytes: CompressionWorkspace.fileSize(of: $0),
                originalDetail: ""
            )
        }
        selectedCompressionIDs.removeAll()
        startCompressionRun()
    }

    /// Runs whatever is already on screen again.
    ///
    /// Editing a photo puts its card back to 대기 중, because showing the previous
    /// framing while claiming the edit was applied would be a lie. Without this
    /// there would be no way to then produce the new version, and the card would
    /// sit at 대기 중 forever.
    func recompress() {
        guard !isCompressing, !compressionItems.isEmpty else { return }
        selectedCompressionIDs.removeAll()
        for index in compressionItems.indices {
            compressionItems[index].id = UUID()
            compressionItems[index].state = .waiting
            compressionItems[index].output = nil
            compressionItems[index].compressedBytes = nil
            compressionItems[index].outputDetail = nil
            compressionItems[index].note = nil
        }
        compressionError = nil
        startCompressionRun()
    }

    private func startCompressionRun() {
        let request = compressionRequest
        compressionHistorySettings = "\(compressionMode.title) · \(compressionLevel.title) · \(compressionImageFormat.title) · \(compressionVideoCodec.title) · 목표 \(CompressionFormat.bytes(compressionTargetBytes))"
        let total = compressionItems.count
        compressionEstimator = CompressionProgressEstimator()
        compressionETA = nil
        isCompressing = true
        compressionStatus = "\(total)개를 확인하고 있습니다."

        compressionTask = Task { [weak self] in
            guard let self else { return }
            let directory: URL
            do {
                directory = try CompressionWorkspace.directory()
            } catch {
                self.compressionError = "작업 폴더를 만들지 못했습니다: \(error.localizedDescription)"
                self.isCompressing = false
                self.compressionTask = nil
                return
            }
            await self.inspectAll(request: request)
            await self.runCompression(request: request, directory: directory)
            self.finishCompression(total: total)
        }
    }

    /// True while a card is waiting for a run that has to be asked for — after an
    /// edit, or after the settings changed since the last pass.
    var hasPendingCompression: Bool {
        !isCompressing && compressionItems.contains { if case .waiting = $0.state { true } else { false } }
    }

    /// Headers only, before any encoding starts: this is what makes the estimate
    /// size-aware, and it is also where a PDF's annotations get flagged while the
    /// user can still change their mind.
    private func inspectAll(request: CompressionRequest) async {
        for index in compressionItems.indices {
            if Task.isCancelled { return }
            let item = compressionItems[index]
            do {
                let info = try await Self.compressor(for: item.kind).inspect(item.source, request: request)
                updateCompression(at: index) {
                    $0.originalBytes = info.bytes
                    $0.originalDetail = info.detail
                }
                compressionEstimator.add(id: item.id, kind: item.kind, estimate: info.estimatedSeconds)
            } catch {
                updateCompression(at: index) { $0.state = .failed(error.localizedDescription) }
                continue
            }
            if item.kind == .pdf, let warning = PDFCompressor.annotationWarning(for: item.source) {
                updateCompression(at: index) { $0.note = warning }
            }
        }
        refreshCompressionETA(force: true)
        compressionStatus = "\(compressionItems.count)개를 압축하고 있습니다."
    }

    /// Photos and PDFs run several at a time because they are pure CPU work and
    /// this Mac has cores to spare — unlike the 누끼 tab, there is no single
    /// resident model to serialise around. Videos still go one at a time: there
    /// is one hardware encoder, and queueing two only makes both slower.
    private func runCompression(request: CompressionRequest, directory: URL) async {
        let pending = compressionItems.indices.filter { !compressionItems[$0].isFailed }
        let videos = pending.filter { compressionItems[$0].kind == .video }
        let rest = pending.filter { compressionItems[$0].kind != .video }
        let limit = max(1, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))

        await withTaskGroup(of: Void.self) { lanes in
            lanes.addTask { [weak self] in
                guard let self else { return }
                for index in videos {
                    if Task.isCancelled { return }
                    await self.compressOne(at: index, request: request, directory: directory)
                }
            }
            lanes.addTask { [weak self] in
                guard let self else { return }
                await withTaskGroup(of: Void.self) { group in
                    var next = 0
                    while next < min(limit, rest.count) {
                        let index = rest[next]
                        next += 1
                        group.addTask { await self.compressOne(at: index, request: request, directory: directory) }
                    }
                    while await group.next() != nil {
                        guard !Task.isCancelled, next < rest.count else { continue }
                        let index = rest[next]
                        next += 1
                        group.addTask { await self.compressOne(at: index, request: request, directory: directory) }
                    }
                }
            }
        }
    }

    private func compressOne(at index: Int, request: CompressionRequest, directory: URL) async {
        guard compressionItems.indices.contains(index) else { return }
        let item = compressionItems[index]
        let identifier = item.id
        let warning = item.note
        let destination = CompressionWorkspace.outputURL(
            for: item.source, extension: Self.outputExtension(for: item, request: request), in: directory
        )
        let started = Date()
        updateCompression(at: index) { $0.state = .working(0) }
        // Per item: the crop belongs to this photo, not to the run.
        var itemRequest = request
        itemRequest.edit = item.edit
        let throttle = ProgressThrottle()
        do {
            let outcome = try await Self.compressor(for: item.kind).compress(
                item.source, to: destination, request: itemRequest
            ) { [weak self] fraction, remaining in
                guard throttle.accept(fraction) else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    // These hops are unstructured, so one can land after the
                    // file has already finished; without the guard a late report
                    // would flip a completed card back to "처리 중".
                    guard self.compressionItems.indices.contains(index), self.compressionItems[index].id == identifier else { return }
                    self.updateCompression(at: index) {
                        if case .working = $0.state { $0.state = .working(fraction) }
                    }
                    if let remaining { self.compressionEstimator.note(id: identifier, remaining: remaining) }
                    self.refreshCompressionETA()
                }
            }
            updateCompression(at: index) {
                $0.output = outcome.output
                $0.compressedBytes = outcome.bytes
                $0.outputDetail = outcome.detail
                // A warning raised while reading the file still matters once it
                // is done — the annotations really are gone from the result.
                $0.note = outcome.note ?? warning
                $0.state = .done
            }
            compressionEstimator.finish(id: identifier, actual: Date().timeIntervalSince(started))
        } catch is CancellationError {
            updateCompression(at: index) { $0.state = .skipped("중단했습니다.") }
            compressionEstimator.drop(id: identifier)
        } catch {
            updateCompression(at: index) { $0.state = .failed(error.localizedDescription) }
            compressionEstimator.drop(id: identifier)
        }
        let completed = compressionItems[index]
        // 파일마다 전체 기록을 다시 쓰지 않는다. `finishCompression`이 한 번에 쓴다.
        ToolHistory.shared.record(Self.compressionHistoryEntry(completed, settings: compressionHistorySettings), deferringSave: true)
        refreshCompressionETA(force: true)
    }

    /// 용량 줄이기에서 `.skipped`는 중단 하나만 뜻한다 — 실패가 아니라 멈춘 것으로 남긴다.
    private static func compressionHistoryEntry(_ item: CompressionItem, settings: String) -> ToolHistoryEntry {
        var cancelled: Bool? = nil
        if case .skipped = item.state { cancelled = true }
        return .init(id: item.id, tool: "Compress", source: item.source, output: item.output,
                     saveName: CompressionWorkspace.saveName(for: item), settings: settings,
                     detail: "\(item.specText) · \(item.statusText)", succeeded: item.isFinished, cancelled: cancelled)
    }

    private func finishCompression(total: Int) {
        // 시작도 못 한 파일은 화면에서만 "중단"으로 바꾸고 기록에는 넣지 않는다.
        var neverStarted = Set<UUID>()
        for index in compressionItems.indices {
            if case .waiting = compressionItems[index].state {
                compressionItems[index].state = .skipped("중단했습니다.")
                neverStarted.insert(compressionItems[index].id)
            }
        }
        // 돌았던 파일은 끝날 때마다 메모리에 기록해 두었다. 여기서 한 번에 쓴다.
        ToolHistory.shared.record(compressionItems.filter { !neverStarted.contains($0.id) }.map {
            Self.compressionHistoryEntry($0, settings: compressionHistorySettings)
        })
        let succeeded = compressionItems.filter(\.isFinished).count
        if Task.isCancelled {
            compressionStatus = "용량 줄이기를 중단했습니다."
        } else if succeeded == total {
            compressionStatus = "\(succeeded)개를 마쳤습니다. \(compressionSavingsText)"
        } else {
            compressionStatus = "\(succeeded)/\(total)개를 마쳤습니다."
        }
        isCompressing = false
        compressionETA = nil
        compressionTask = nil
    }

    func stopCompression() {
        guard isCompressing else { return }
        compressionStatus = "중단하는 중"
        compressionTask?.cancel()
        // ffmpeg is the only helper here that runs long enough to need chasing.
        // FFmpegHandle's cancellation handler terminates only this encode.
    }

    private func updateCompression(at index: Int, _ change: (inout CompressionItem) -> Void) {
        guard compressionItems.indices.contains(index) else { return }
        change(&compressionItems[index])
    }

    /// Throttled: ffmpeg reports twice a second and four photos can finish at
    /// once, and republishing the estimate on every one of those makes the whole
    /// tab flicker.
    private func refreshCompressionETA(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(compressionETAUpdatedAt) >= 0.25 else { return }
        compressionETAUpdatedAt = now
        compressionETA = compressionEstimator.isEmpty ? nil : compressionEstimator.remainingSeconds
    }

    // MARK: 저장

    func saveCompressed(_ item: CompressionItem) {
        guard let output = item.output else {
            compressionError = "결과 파일을 찾지 못했습니다."
            return
        }
        let panel = NSSavePanel()
        panel.title = "압축한 파일 저장"
        panel.nameFieldStringValue = CompressionWorkspace.saveName(for: item)
        if let folder = lastCompressionSaveFolder { panel.directoryURL = folder }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try LocalFileStorage.copyPreservingDestination(output, to: url)
            ToolHistory.shared.markSaved(id: item.id, at: url)
            lastCompressionSaveFolder = url.deletingLastPathComponent()
            compressionStatus = "저장했습니다: \(url.lastPathComponent)"
        } catch {
            compressionError = "저장하지 못했습니다: \(error.localizedDescription)"
        }
    }

    func saveAllCompressed() {
        saveCompressed(compressionItems.filter(\.isFinished), title: "압축한 파일을 저장할 폴더 선택")
    }

    func saveSelectedCompressed() {
        saveCompressed(compressionItems.filter { selectedCompressionIDs.contains($0.id) && $0.isFinished }, title: "선택한 파일을 저장할 폴더 선택")
    }

    private func saveCompressed(_ finished: [CompressionItem], title: String) {
        guard !finished.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "저장"
        if let folder = lastCompressionSaveFolder { panel.directoryURL = folder }
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        var saved = 0
        for item in finished {
            guard let output = item.output else { continue }
            let target = CompressionWorkspace.uniqueURL(in: directory, name: CompressionWorkspace.saveName(for: item))
            do {
                try FileManager.default.copyItem(at: output, to: target)
                ToolHistory.shared.markSaved(id: item.id, at: target)
                saved += 1
            } catch {
                compressionError = "저장하지 못했습니다: \(error.localizedDescription)"
            }
        }
        lastCompressionSaveFolder = directory
        compressionStatus = "\(saved)개를 저장했습니다: \(directory.lastPathComponent)"
        NSWorkspace.shared.activateFileViewerSelecting([directory])
    }

    func toggleCompressionSelection(_ id: CompressionItem.ID) {
        if selectedCompressionIDs.contains(id) { selectedCompressionIDs.remove(id) } else { selectedCompressionIDs.insert(id) }
    }

    func selectAllCompressed() { selectedCompressionIDs = Set(compressionItems.filter(\.isFinished).map(\.id)) }

    func deleteSelectedCompressed() {
        guard !isCompressing, !selectedCompressionIDs.isEmpty else { return }
        let removing = compressionItems.filter { selectedCompressionIDs.contains($0.id) }
        for output in removing.compactMap(\.output) { try? FileManager.default.removeItem(at: output) }
        compressionItems.removeAll { selectedCompressionIDs.contains($0.id) }
        let count = removing.count
        selectedCompressionIDs.removeAll()
        compressionStatus = "선택한 \(count)개 결과를 삭제했습니다. 원본은 그대로입니다."
    }

    /// Two photos from different folders can share a name, and a batch save must
    /// not have the second silently replace the first.
    func copyCompressed(_ item: CompressionItem) {
        guard let output = item.output else {
            compressionError = "결과 파일을 찾지 못했습니다."
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([output as NSURL])
        compressionStatus = "클립보드에 복사했습니다: \(item.source.lastPathComponent)"
    }

    /// The Photos import runs in the view (that is where the picker lives) but
    /// the status line belongs to the controller, so it gets one way in.
    func reportCompressionStatus(_ text: String) {
        compressionStatus = text
    }

    func clearCompression() {
        guard !isCompressing else { return }
        compressionItems = []
        selectedCompressionIDs.removeAll()
        compressionError = nil
        compressionStatus = "사진·PDF·영상을 넣으면 이 Mac에서 용량을 줄입니다."
    }

    // MARK: 색 저장

    private static func components(of color: Color) -> CutoutBackground.Color? {
        guard let srgb = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        return CutoutBackground.Color(red: srgb.redComponent, green: srgb.greenComponent, blue: srgb.blueComponent)
    }

    static func hex(from color: Color) -> String {
        guard let parts = components(of: color) else { return "#FFFFFF" }
        return String(format: "#%02X%02X%02X", Int(parts.red * 255), Int(parts.green * 255), Int(parts.blue * 255))
    }

    fileprivate static func color(fromHex hex: String?) -> Color? {
        guard var value = hex?.trimmingCharacters(in: .whitespaces), value.hasPrefix("#") else { return nil }
        value.removeFirst()
        guard value.count == 6, let number = UInt32(value, radix: 16) else { return nil }
        return Color(
            red: Double((number >> 16) & 0xFF) / 255,
            green: Double((number >> 8) & 0xFF) / 255,
            blue: Double(number & 0xFF) / 255
        )
    }

    /// Reuses the same one-at-a-time queue and Korean note prompts the transcript
    /// organiser uses, so recognised slides become notes in the same house style.
    func organizeRecognizedText() {
        guard !recognizedText.isEmpty, !isRecognizingDocument else { return }
        let run = TranscriptRun(
            id: UUID(), recordingID: "ocr:\(UUID().uuidString)", createdAt: .now, completedAt: .now,
            duration: 0, settings: .init(), backend: nil, text: recognizedText, segments: [],
            engineVersion: "vision-ocr", isLegacy: false
        )
        recognizedNoteText = ""
        enqueueOrganization(run, titleOverride: recognizedSourceName.isEmpty ? "인식한 문서" : recognizedSourceName)
    }

    private func enqueueTranscription(_ recording: RecordingItem) {
        let item = ProcessingQueueItem(
            id: UUID(),
            kind: .transcription,
            title: recording.title,
            detail: "\(asrModel.title) · \(transcriptionLanguage.title)",
            enqueuedAt: Date()
        )
        let payload = TranscriptionQueuePayload(
            recording: recording,
            asrModel: asrModel,
            diarization: diarization,
            timestampMode: transcriptionTimestampMode,
            language: transcriptionLanguage
        )
        processingQueueState.enqueue(.init(item: item, payload: .transcription(payload)))
        processingQueue = processingQueueState.items
        startNextProcessingItemIfNeeded()
    }

    private func startTranscription(_ payload: TranscriptionQueuePayload) {
        guard !isTranscribing, !isOrganizingTranscript else {
            // Leave the work queued; the running job's completion restarts it.
            activeProcessingItemID = nil
            return
        }
        let recording = payload.recording
        let fileURL = recording.url
        isTranscribing = true
        transcriptionError = nil
        transcriptionText = ""
        transcriptionStep = 1
        transcriptionStartedAt = Date()
        transcriptionETA = nil
        transcribingRecordingID = recording.id
        TranscriptionMeter.shared.reset()
        // Earlier runs of this model on this Mac, for the time left until this run
        // has measured its own pace. Read once, not on every progress tick.
        let historicalRatio = TranscriptionMeter.measuredRatio(
            runs: Array(transcriptArchive.runsByRecording.values.joined()),
            audioDurations: Dictionary(recordings.map { ($0.id, $0.duration) }, uniquingKeysWith: { first, _ in first }),
            model: payload.asrModel, diarization: payload.diarization, timestampMode: payload.timestampMode
        )
        transcriptionTask = Task { [weak self] in
            guard let self else { return }
            do {
                let startedAt = Date()
                let settings = TranscriptionSettingsSnapshot(asrModel: payload.asrModel, diarization: payload.diarization, timestampMode: payload.timestampMode, language: payload.language)
                let result = try await TranscriptionService().transcribe(fileURL, asrModel: payload.asrModel, diarization: payload.diarization, timestampMode: payload.timestampMode, language: payload.language, recognition: { fraction in
                    await MainActor.run { TranscriptionMeter.shared.record(recognized: fraction) }
                }) { [weak self] detail in
                    await MainActor.run {
                        self?.transcriptionDetail = detail
                        if let prefix = detail.split(separator: " ").first, let step = Int(prefix.split(separator: "/").first ?? "") {
                            TranscriptionMeter.shared.markWorkStarted()
                            self?.transcriptionStep = max(self?.transcriptionStep ?? 0, step)
                            self?.updateETA(recordingDuration: recording.duration, historicalRatio: historicalRatio)
                        }
                    }
                }
                let completedAt = Date()
                // Measured from when the model work began, not from when the job joined
                // the queue: this is the number later runs estimate their time from.
                let workStartedAt = TranscriptionMeter.shared.workStartedAt ?? startedAt
                let run = TranscriptRun(
                    id: UUID(), recordingID: recording.id, createdAt: startedAt, completedAt: completedAt,
                    duration: completedAt.timeIntervalSince(workStartedAt), settings: settings, backend: result.backend,
                    text: result.text, segments: result.segments, engineVersion: "mlx-qwen3-asr-v2", isLegacy: false
                )
                transcriptArchive.runsByRecording[recording.id, default: []].append(run)
                // A save failure here would silently lose a transcript that took minutes.
                persistTranscriptArchive { [weak self] failure in self?.transcriptionError = failure }
                selectedTranscriptRunID = run.id
                transcriptionText = run.text
                if automaticallyOrganizeTranscripts { enqueueOrganization(run) }
                transcriptionStep = 4
                transcriptionDetail = "전사 완료. 모델 프로세스가 종료되어 메모리를 반환했습니다."
            } catch is CancellationError {
                transcriptionError = nil
                transcriptionDetail = "전사를 중단했고 음성 인식 프로세스를 종료했습니다. 기존 전사 결과는 유지됩니다."
            } catch {
                transcriptionError = error.localizedDescription
                transcriptionDetail = "전사에 실패했습니다. 파일과 화자 분리 설정을 확인해 주세요."
            }
            isTranscribing = false
            transcribingRecordingID = nil
                transcriptionETA = nil
                TranscriptionMeter.shared.reset()
                transcriptionTask = nil
                finishActiveProcessingItem()
            }
        }

    /// Time left, from measurements only. While recognition runs, the pace this run
    /// has kept between its own chunk reports; before that, and for the stages after
    /// it, how long earlier runs of the same model took per second of audio. With
    /// neither, nothing is claimed — the card says 계산 중 instead of guessing.
    private func updateETA(recordingDuration duration: TimeInterval, historicalRatio: Double?) {
        let meter = TranscriptionMeter.shared
        if transcriptionStep == 2, let remaining = meter.remainingRecognition() {
            transcriptionETA = remaining
            return
        }
        guard let ratio = historicalRatio, duration > 0, let started = meter.workStartedAt else {
            transcriptionETA = nil
            return
        }
        let remaining = duration * ratio - Date().timeIntervalSince(started)
        // Past the earlier runs' pace, the honest answer is that it is not known.
        transcriptionETA = remaining > 0 ? remaining : nil
    }

    func transcribe(recording: RecordingItem) {
        selectedRecordingID = recording.id
        selectLatestTranscript(for: recording)
        guard recording.isLocallyAvailable else {
            transcriptionError = "이 녹음은 iCloud에만 있습니다. 음성 메모 앱에서 먼저 재생해 원본을 다운로드한 뒤 새로고침해 주세요."
            return
        }
        transcribe(fileURL: recording.url)
    }

    func selectedTranscriptFor(_ recording: RecordingItem) -> String? {
        if let current = transcriptArchive.runs(for: recording.id).first { return current.text }
        let legacyID = "voice:file:\(recording.url.path)"
        guard let legacy = transcriptArchive.runs(for: legacyID).first else { return nil }
        var migrated = legacy
        migrated.recordingID = recording.id
        transcriptArchive.runsByRecording[recording.id, default: []].append(migrated)
        persistTranscriptArchive()
        return migrated.text
    }

    func transcriptRuns(for recording: RecordingItem) -> [TranscriptRun] {
        _ = selectedTranscriptFor(recording)
        return transcriptArchive.runs(for: recording.id)
    }

    func selectRecording(_ recording: RecordingItem) {
        // Playback belongs to the take on screen: moving the selection must not
        // leave the previous recording playing behind the new one.
        recordingPlayer.stopUnless(recording)
        selectedRecordingID = recording.id
        selectLatestTranscript(for: recording)
    }

    func selectTranscript(_ id: UUID) {
        selectedTranscriptRunID = id
        selectedOrganizationRunID = nil
        transcriptionText = selectedTranscriptRun?.text ?? ""
    }

    private func selectLatestTranscript(for recording: RecordingItem) {
        let run = transcriptRuns(for: recording).first
        selectedTranscriptRunID = run?.id
        selectedOrganizationRunID = nil
        transcriptionText = run?.text ?? ""
    }

    func organizationRuns(for transcript: TranscriptRun) -> [TranscriptOrganizationRun] {
        transcriptArchive.organizations(for: transcript.id)
    }

    func organizationPrompt(for kind: TranscriptOrganizationKind) -> String {
        switch kind {
        case .automatic: lectureOrganizationPrompt
        case .lecture: lectureOrganizationPrompt + "\n사용자가 강의로 지정했다. 강의 출력 형식을 사용한다."
        case .meeting: meetingOrganizationPrompt + "\n사용자가 회의로 지정했다. 회의 출력 형식을 사용한다."
        case .seminar: generalOrganizationPrompt + "\n사용자가 세미나로 지정했다. 세미나 출력 형식을 사용한다."
        case .general: generalOrganizationPrompt
        }
    }

    func organizeSelectedTranscript() {
        guard let run = selectedTranscriptRun else { return }
        enqueueOrganization(run)
    }

    private func enqueueOrganization(_ run: TranscriptRun, titleOverride: String? = nil) {
        // The reader's own name for the take, so an exported transcript is
        // filed as 회로이론 3주차 rather than as 녹음 2026-08-25 154002.
        let recordingTitle = titleOverride
            ?? recordings.first { $0.id == run.recordingID }.map { recordingOrganizer.displayTitle(for: $0) }
            ?? "저장된 전사"
        let item = ProcessingQueueItem(
            id: UUID(),
            kind: .organization,
            title: recordingTitle,
            detail: "\(organizationKind.title) · \(organizationDetailLevel.title) · \(TranscriptOrganizer.displayName(summaryModel))",
            enqueuedAt: Date()
        )
        let payload = OrganizationQueuePayload(
            transcript: run,
            recordingTitle: recordingTitle,
            kind: organizationKind,
            detail: organizationDetailLevel,
            prompt: organizationPrompt(for: organizationKind),
            model: summaryModel
        )
        processingQueueState.enqueue(.init(item: item, payload: .organization(payload)))
        processingQueue = processingQueueState.items
        startNextProcessingItemIfNeeded()
    }

    private func startOrganization(_ payload: OrganizationQueuePayload) {
        guard !isTranscribing, !isOrganizingTranscript else {
            activeProcessingItemID = nil
            return
        }
        organizationTask = Task { [weak self] in
            await self?.organizeTranscript(payload)
            self?.finishActiveProcessingItem()
        }
    }

    private func organizeTranscript(_ payload: OrganizationQueuePayload) async {
        let run = payload.transcript
        isOrganizingTranscript = true
        organizationError = nil
        organizationStartedAt = Date()
        organizationETA = TranscriptOrganizer.estimatedDuration(for: run)
        let kind = payload.kind
        let detailLevel = payload.detail
        let prompt = payload.prompt
        let organizer = TranscriptOrganizer(model: payload.model)
        // 중단 문구는 설정이 아니라 지금 도는 작업의 모델을 따라야 한다.
        runningOrganizationModel = payload.model
        defer {
            isOrganizingTranscript = false
            organizationETA = nil
            runningOrganizationModel = nil
        }
        do {
            let startedAt = Date()
            let text = try await organizer.organize(transcript: run, detail: detailLevel, prompt: prompt) { [weak self] detail in
                await MainActor.run {
                    self?.organizationDetail = detail
                    if let started = self?.organizationStartedAt, let eta = self?.organizationETA {
                        self?.organizationETA = max(10, eta - Date().timeIntervalSince(started))
                        self?.organizationStartedAt = Date()
                    }
                }
            }
            let completedAt = Date()
            let organization = TranscriptOrganizationRun(
                id: UUID(), transcriptRunID: run.id, createdAt: startedAt, completedAt: completedAt,
                duration: completedAt.timeIntervalSince(startedAt), kind: kind, detail: detailLevel,
                model: payload.model, promptSnapshot: prompt, text: text
            )
            if run.recordingID.hasPrefix("ocr:") {
                // Recognised text is not a recording, so it gets no archive entry;
                // the result belongs to the document panel that asked for it.
                recognizedNoteText = text
            } else {
                transcriptArchive.organizationsByTranscript[run.id.uuidString, default: []].append(organization)
                persistTranscriptArchive { [weak self] failure in self?.organizationError = failure }
                selectedOrganizationRunID = organization.id
            }
            organizationDetail = GoogleAIStudio.isRemote(payload.model)
                ? "AI 정리 완료 · Google AI Studio"
                : "AI 정리 완료. 로컬 모델을 언로드하고 있습니다."
        } catch is CancellationError {
            organizationError = nil
            organizationDetail = GoogleAIStudio.isRemote(payload.model)
                ? "AI 정리를 중단했습니다. 전사 원문과 기존 정리는 유지됩니다."
                : "AI 정리를 중단했고 로컬 모델을 해제했습니다. 전사 원문과 기존 정리는 유지됩니다."
        } catch {
            organizationError = error.localizedDescription
            organizationDetail = "AI 정리에 실패했습니다. 전사 원문은 그대로 보존되어 있습니다."
        }
        await organizer.unload()
        organizationTask = nil
    }

    func copyTranscription() {
        guard !selectedTranscript.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(selectedTranscript, forType: .string)
    }

    func copySelectedOrganization() {
        guard let text = selectedOrganizationRun?.text, !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func toggleRecording() {
        if audioRecorder.isRecording {
            mostRecentRecording = audioRecorder.stop()
            refreshRecordings(selecting: mostRecentRecording)
            reportRecordingStatus(mostRecentRecording == nil ? "녹음을 저장하지 못했습니다." : "녹음이 저장되었습니다. 전사 버튼으로 바로 전사할 수 있습니다.")
            return
        }
        // 앞 녹음이 어떻게 끝났다는 말은 새 녹음이 시작되는 순간 사실이 아니게 된다.
        reportRecordingStatus(nil)
        Task {
            if await audioRecorder.start() {
                reportRecordingStatus("녹음 중입니다. 전사는 녹음과 같이 돌릴 수 있습니다.")
            }
        }
    }

    /// 사람이 누르지 않았는데 녹음이 끝났다 — 뚜껑을 닫았거나, Mac이 잠들었거나, 마이크가
    /// 사라졌거나. 끝난 자리에 사람이 없었을 수 있으므로, 보관함에 넣어 고르고 왜 끝났는지
    /// 화면에 남긴다.
    private func recordingEndedOnItsOwn(_ url: URL?, _ message: String) {
        mostRecentRecording = url
        refreshRecordings(selecting: url)
        reportRecordingStatus(message)
    }

    /// 녹음에 대한 말은 녹음의 줄에 적는다. 전사가 도는 중에도 지워지지 않고, 전사가
    /// 돌지 않을 때에도 보인다.
    private func reportRecordingStatus(_ status: String?) {
        recordingStatus = status
    }

    /// Scanning the Voice Memos database and probing durations is file I/O, so it
    /// runs off the main actor; blocking here froze app launch and every rename,
    /// delete, or refresh once the library grew.
    func refreshRecordings(selecting url: URL? = nil) {
        recordingLibraryStatus = "녹음 보관함을 불러오는 중"
        // A take still being written has no finalised MPEG-4 container, so it would
        // sit in the library as a recording that can only fail — and the repair pass
        // inside `load` must not touch a file the recorder still has open, which is
        // why this is read before the scan starts rather than after it.
        let recording = audioRecorder.currentFileURL
        let report: @Sendable (String) -> Void = { [weak self] status in
            Task { @MainActor [weak self] in self?.recordingLibraryStatus = status }
        }
        Task { [weak self] in
            let library = await Task.detached(priority: .utility) {
                RecordingLibrary.load(skipping: recording, status: report)
            }.value
            guard let self else { return }
            let external = self.transcriptArchive.externalRecordings.values.compactMap(\.item)
            let inProgress = recording?.standardizedFileURL.path
            self.recordings = Dictionary((library + external).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                .values.filter { $0.url.standardizedFileURL.path != inProgress }
                .sorted { $0.date > $1.date }
            self.recordingLibraryStatus = self.recordings.isEmpty
                ? "녹음 파일을 찾지 못했습니다. Voice Memos 접근 권한을 확인해 주세요."
                : "\(self.recordings.count)개 녹음"
            if let url, let match = self.recordings.first(where: { $0.url.standardizedFileURL == url.standardizedFileURL }) {
                self.selectedRecordingID = match.id
            }
            // A take that left the library — deleted elsewhere, or on a volume that
            // went away — must not keep playing behind a window that no longer
            // shows it, where nothing can stop it.
            if let playing = self.recordingPlayer.recordingID, !self.recordings.contains(where: { $0.id == playing }) {
                self.recordingPlayer.stop()
            }
        }
    }

    private func ensureRecording(for url: URL) -> RecordingItem {
        if let existing = recordings.first(where: { $0.url.standardizedFileURL == url.standardizedFileURL }) { return existing }
        let standardized = url.standardizedFileURL
        let id = "file:\(standardized.path)"
        let date = (try? standardized.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .now
        let duration = (try? AVAudioPlayer(contentsOf: standardized).duration) ?? 0
        let metadata = ArchivedRecordingMetadata(
            id: id, title: standardized.deletingPathExtension().lastPathComponent,
            path: standardized.path, date: date, duration: duration
        )
        transcriptArchive.externalRecordings[id] = metadata
        persistTranscriptArchive()
        let item = metadata.item ?? RecordingItem(id: id, source: .file, title: metadata.title, url: standardized, date: date, duration: duration, isLocallyAvailable: true)
        recordings.append(item)
        recordings.sort { $0.date > $1.date }
        selectedRecordingID = id
        return item
    }

    func requestVoiceMemoDownload(_ recording: RecordingItem) {
        guard recording.source == .voiceMemos, !recording.isLocallyAvailable,
              !downloadingRecordingIDs.contains(recording.id) else { return }
        downloadingRecordingIDs.insert(recording.id)
        selectedRecordingID = recording.id
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(recording.title, forType: .string)
        recordingLibraryStatus = "음성 메모에서 ‘\(recording.title)’을 눌러 주세요 · 완료는 자동 확인합니다"
        let applicationURL = URL(fileURLWithPath: "/System/Applications/VoiceMemos.app")
        NSWorkspace.shared.openApplication(at: applicationURL, configuration: .init()) { _, error in
            if let error {
                Task { @MainActor in
                    self.downloadingRecordingIDs.remove(recording.id)
                    self.transcriptionError = "음성 메모 앱을 열지 못했습니다: \(error.localizedDescription)"
                }
            }
        }

        Task { [weak self] in
            guard let self else { return }
            for _ in 0..<90 {
                try? await Task.sleep(for: .seconds(2))
                let size = (try? recording.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                if size > 0 {
                    self.refreshRecordings()
                    self.downloadingRecordingIDs.remove(recording.id)
                    self.recordingLibraryStatus = "다운로드 완료 · \(self.recordings.count)개 녹음"
                    return
                }
            }
            self.downloadingRecordingIDs.remove(recording.id)
            self.recordingLibraryStatus = "다운로드 대기 시간이 지났습니다 · 음성 메모에서 항목 상태를 확인해 주세요"
        }
    }

    /// `transcripts.json` runs to megabytes. It is written off the main thread, in
    /// order, and a quit waits for the last write. A failure still reaches the
    /// screen: losing a transcript that took minutes must never be silent.
    private func persistTranscriptArchive(onFailure report: (@MainActor @Sendable (String) -> Void)? = nil) {
        let report = report ?? { [weak self] failure in self?.transcriptionError = failure }
        TranscriptArchiveWriter.shared.save(transcriptArchive) { failure in report(failure) }
    }

    func rename(_ recording: RecordingItem, to proposedName: String) {
        guard recording.source == .app else { return }
        let name = proposedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let safeName = name.replacingOccurrences(of: "/", with: "-")
        let destination = recording.url.deletingLastPathComponent().appendingPathComponent(safeName).appendingPathExtension(recording.url.pathExtension)
        do {
            try FileManager.default.moveItem(at: recording.url, to: destination)
            let destinationID = "app:\(destination.path)"
            if let runs = transcriptArchive.runsByRecording.removeValue(forKey: recording.id) {
                transcriptArchive.runsByRecording[destinationID] = runs.map {
                    var value = $0; value.recordingID = destinationID; return value
                }
                persistTranscriptArchive { [weak self] failure in self?.transcriptionError = failure }
            }
            // The name and tags are keyed by the same ID as the transcripts, and
            // used to be left behind under the old one.
            recordingOrganizer.move(from: recording.id, to: destinationID)
            refreshRecordings(selecting: destination)
        } catch { transcriptionError = "이름을 변경하지 못했습니다: \(error.localizedDescription)" }
    }

    func delete(_ recording: RecordingItem) {
        guard recording.source == .app else { return }
        do {
            recordingPlayer.stop(ifPlaying: recording)
            try FileManager.default.trashItem(at: recording.url, resultingItemURL: nil)
            // The AI 정리 of each removed transcript goes too; nothing could reach it again.
            for run in transcriptArchive.runsByRecording.removeValue(forKey: recording.id) ?? []
            where !transcriptArchive.runsByRecording.values.contains(where: { $0.contains { $0.id == run.id } }) {
                transcriptArchive.organizationsByTranscript[run.id.uuidString] = nil
            }
            persistTranscriptArchive()
            recordingOrganizer.forget(recording.id)
            if selectedRecordingID == recording.id { selectedRecordingID = nil; transcriptionText = "" }
            refreshRecordings()
        } catch { transcriptionError = "녹음을 휴지통으로 옮기지 못했습니다: \(error.localizedDescription)" }
    }

    func chooseVoiceMemosFolder() {
        let panel = NSOpenPanel()
        panel.title = "Voice Memos의 Recordings 폴더 선택"
        panel.message = "Voice Memos 녹음을 읽기 전용으로 표시하기 위해 Recordings 폴더를 선택하세요."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = RecordingLibrary.voiceMemosDirectory()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        RecordingLibrary.saveVoiceMemosDirectory(url)
        refreshRecordings()
    }

}
