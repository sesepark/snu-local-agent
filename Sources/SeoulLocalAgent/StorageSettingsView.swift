import AppKit
import SwiftUI

struct ResultStorageEntry: Identifiable, Sendable {
    var url: URL
    var bytes: Int64
    var id: String { url.path }
}

enum ResultStorage {
    static var root: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "SeoulLocalAgent/ProcessingResults") }
    static func owned(_ url: URL, root: URL = Self.root) -> Bool {
        url.standardizedFileURL.deletingLastPathComponent().path == root.standardizedFileURL.path
            && url.resolvingSymlinksInPath().deletingLastPathComponent().path == root.resolvingSymlinksInPath().path
            && ((try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true)
    }
    static func inspect(root: URL = Self.root) -> [ResultStorageEntry] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.filter { owned($0, root: root) }.map { folder in
            let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            var bytes: Int64 = 0
            while let url = enumerator?.nextObject() as? URL {
                let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                if values?.isSymbolicLink == true { enumerator?.skipDescendants(); continue }
                if values?.isRegularFile == true { bytes += Int64(values?.fileSize ?? 0) }
            }
            return ResultStorageEntry(url: folder, bytes: bytes)
        }.sorted { $0.bytes > $1.bytes }
    }
}

struct StorageSettingsView: View {
    @ObservedObject var controller: AutomationController
    @State private var inspecting = true
    @State private var entries: [ResultStorageEntry] = []
    @State private var pendingTrash: ResultStorageEntry?
    @State private var status: String?
    @State private var localBusy = false
    @State private var restoring: String?
    private let coreFiles = ["state.json", "briefing-archive.json"]
    private var directory: URL { ResultStorage.root.deletingLastPathComponent() }
    private var busy: Bool { controller.busyToolCount > 0 || controller.isRunning || controller.isTranscribing || controller.isOrganizingTranscript || controller.isRecognizingDocument || localBusy }
    var body: some View {
        Form {
            Section("앱이 만든 결과") {
                Text("원본과 별도로 저장한 파일은 정리 대상에서 제외됩니다. 지난 내역은 유지되며, 앱 결과를 지우면 별도로 저장하지 않은 결과는 휴지통에서 복원해야 합니다.")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(entries) { entry in
                    HStack {
                        Text(entry.url.lastPathComponent)
                        Spacer()
                        Text(ByteCountFormatter.string(fromByteCount: entry.bytes, countStyle: .file)).monospacedDigit()
                        Button("휴지통으로") { pendingTrash = entry }.disabled(busy)
                    }
                }
                if entries.isEmpty { Text(inspecting ? "사용량을 읽는 중입니다…" : "정리할 결과 파일이 없습니다.").foregroundStyle(.secondary) }
                Button("사용량 다시 읽기") { refresh() }
            }
            Section("저장 파일 복구") {
                Text("저장할 때 직전 사본을 보관합니다. 복구 전 현재 파일도 별도 사본으로 남깁니다. 작업을 모두 마친 뒤 복구하세요.").font(.caption)
                ForEach(coreFiles, id: \.self) { name in
                    HStack {
                        Text(name)
                        Spacer()
                        Button("직전 사본 복구") { restoring = name }
                            .disabled(busy || !FileManager.default.fileExists(atPath: directory.appending(path: name).appendingPathExtension("previous").path))
                    }
                }
                Button("저장 폴더 열기") { NSWorkspace.shared.open(directory) }
            }
            if let status { Section { Text(status).textSelection(.enabled) } }
        }.formStyle(.grouped)
        .task {
            refresh()
            for await work in await LocalModelCoordinator.shared.updates() {
                localBusy = work.active != nil
            }
        }
        .confirmationDialog("이 도구의 앱 결과를 휴지통으로 옮길까요?", isPresented: Binding(get: { pendingTrash != nil }, set: { if !$0 { pendingTrash = nil } })) {
            Button("휴지통으로 이동", role: .destructive) { if let entry = pendingTrash { recycle(entry) }; pendingTrash = nil }
        }
        .confirmationDialog("직전 사본으로 복구할까요?", isPresented: Binding(get: { restoring != nil }, set: { if !$0 { restoring = nil } })) {
            Button("복구") { if let name = restoring { restore(name) }; restoring = nil }
        }
    }
    private func refresh() {
        inspecting = true
        Task { entries = await Task.detached { ResultStorage.inspect() }.value; inspecting = false }
    }
    private func recycle(_ entry: ResultStorageEntry) {
        guard !busy, ResultStorage.owned(entry.url) else { return }
        NSWorkspace.shared.recycle([entry.url]) { _, error in
            Task { @MainActor in status = error?.localizedDescription ?? "앱 결과를 휴지통으로 옮겼습니다."; refresh() }
        }
    }
    private func restore(_ name: String) {
        guard !busy, coreFiles.contains(name) else { return }
        let target = directory.appending(path: name)
        let backup = target.appendingPathExtension("previous")
        do {
            let data = try Data(contentsOf: backup)
            switch name {
            case "state.json": _ = try JSONDecoder().decode(PersistentState.self, from: data)
            case "briefing-archive.json": _ = try JSONDecoder().decode(BriefingArchiveState.self, from: data)
            default: return
            }
            if FileManager.default.fileExists(atPath: target.path) {
                let preserved = directory.appending(path: name + ".before-recovery-" + UUID().uuidString)
                try FileManager.default.copyItem(at: target, to: preserved)
            }
            try LocalFileStorage.copyPreservingDestination(backup, to: target)
            controller.briefingArchive.reload()
            controller.briefingHealth = BriefingHealth.load()
            status = "직전 사본을 복구했습니다. 복구 전 파일도 보존했습니다."
        } catch { status = "복구하지 못했습니다: " + error.localizedDescription }
    }
}
