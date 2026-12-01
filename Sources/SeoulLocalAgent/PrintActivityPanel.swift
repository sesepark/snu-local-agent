import SwiftUI

/// Current work stays visible; finished work starts collapsed at the bottom.
struct PrintActivityPanel: View {
    @ObservedObject var model: PrintModel
    var history = false
    @State private var expanded = false
    @State private var showAll = false

    private var jobs: [PrintJobStatus] {
        if history { return model.historyJobs }
        let linked = Set(model.currentDocuments.compactMap(\.jobID))
        return model.activeJobs.filter { !linked.contains($0.id) }
    }
    private var historyDocuments: [PrintModel.Document] {
        model.documents.filter { document in
            model.isFinished(document) && !model.printJobs.contains(where: { $0.id == document.jobID })
        }
    }
    private var isStale: Bool {
        if case .failed = model.status { return true }
        return !model.jobsAvailable
    }
    private var fallback: [PrintQueueEntry] {
        model.queue.filter { entry in
            entry.id.hasPrefix(model.selectedPrinter + "-") && !model.printJobs.contains { $0.id == entry.id }
                && !model.currentDocuments.contains { $0.jobID == entry.id } && !model.isOutputConfirmed(entry.id)
        }
    }
    var body: some View {
        if history {
            DisclosureGroup(isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: Spacing.m) {
                    ForEach(Array(jobs.prefix(showAll ? 50 : 5))) { job in jobRow(job) }
                    // A document can outlive the server's bounded job history.
                    ForEach(historyDocuments) { document in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(document.source.lastPathComponent).font(.callout)
                                Text(model.statusText(for: document)).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("미리보기") { model.previewing = .init(id: document.id) }
                                .disabled(document.composed == nil)
                            if let id = document.jobID, model.isOutputConfirmed(id) {
                                Button("확인 되돌리기") { model.undoOutputConfirmation(id) }
                            }
                        }
                    }
                    if jobs.isEmpty && historyDocuments.isEmpty {
                        Text("지난 출력 내역이 없습니다.").font(.caption).foregroundStyle(.secondary)
                    }
                    if jobs.count > 5 {
                        Button(showAll ? "간략히 보기" : "최근 50건 보기") { showAll.toggle() }
                    }
                    Text("서버 처리 완료는 프린터에 데이터를 넘긴 상태입니다. 종이를 직접 확인한 작업에는 ‘출력물 확인 완료’가 표시됩니다.")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(.top, Spacing.m)
            } label: {
                Label("지난 출력 내역 · \(jobs.count + historyDocuments.count)건", systemImage: "clock.arrow.circlepath").font(.headline)
            }.padding(Spacing.l).glassPanel()
        } else {
            VStack(alignment: .leading, spacing: Spacing.m) {
                HStack {
                    Label("출력 진행 · 대기 \(model.activeJobs.count)건", systemImage: "printer.filled.and.paper").font(.headline)
                    Spacer()
                    if model.status == .checking { ProgressView().controlSize(.small) }
                    Button("현황 새로고침") { Task { await model.refresh() } }.disabled(model.status == .checking)
                }
                HStack {
                    Toggle("진행 중 자동 갱신 · 5초", isOn: $model.monitorsPrintActivity).toggleStyle(.checkbox)
                    Spacer()
                    if let checked = model.lastCheckedAt {
                        Text("확인 \(checked.formatted(date: .omitted, time: .standard))").foregroundStyle(.secondary)
                    }
                }.font(.caption)
                if isStale {
                    Label("최신 작업 상태를 확인하지 못했습니다. 이전 상태가 남아 있을 수 있습니다.", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
                ForEach(jobs) { job in jobRow(job) }
                ForEach(fallback) { entry in
                    HStack {
                        Text("\(entry.id) · 서버 큐 대기/처리 중").font(.caption)
                        Spacer()
                        Button("작업 취소") { model.cancel(entry) }.font(.caption).disabled(model.cancelingJobs.contains(entry.id) || model.status != .ready)
                    }
                }
                if model.activeJobs.isEmpty && fallback.isEmpty {
                    Text("진행 중인 서버 작업이 없습니다.").font(.caption).foregroundStyle(.secondary)
                }
                Text("전송률은 파일 업로드, 처리 매수는 서버 보고입니다. 실제 종이가 나온 매수는 프린터가 제공하지 않습니다.")
                    .font(.caption2).foregroundStyle(.secondary)
            }.padding(Spacing.l).glassPanel()
        }
    }

    private func jobRow(_ job: PrintJobStatus) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(alignment: .top) {
                Image(systemName: model.isOutputConfirmed(job.id) ? "checkmark.circle.fill" : symbol(job.state))
                    .foregroundStyle(model.isOutputConfirmed(job.id) ? .green : color(job.state))
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.title(for: job)).font(.callout).lineLimit(2).textSelection(.enabled)
                    Text(model.isOutputConfirmed(job.id) ? "출력물 확인 완료" : job.state.title)
                        .font(.caption).foregroundStyle(color(job.state))
                }
                Spacer()
                if !job.state.isTerminal && !model.isOutputConfirmed(job.id) {
                    Button("작업 취소") { model.cancel(PrintQueueEntry(id: job.id, owner: "", bytes: 0, submitted: "")) }
                        .font(.caption).disabled(model.cancelingJobs.contains(job.id) || !model.jobsAvailable || model.status != .ready)
                }
            }
            HStack {
                Text(job.progressText).font(.caption).monospacedDigit()
                Spacer()
                if let date = job.createdAt { Text(date.formatted(date: .abbreviated, time: .shortened)).font(.caption2).foregroundStyle(.secondary) }
            }
            if let progress = job.progress, !job.state.isTerminal, !model.isOutputConfirmed(job.id) {
                ProgressView(value: progress).tint(color(job.state))
            }
            HStack {
                Text(job.id).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                Spacer()
                if model.isOutputConfirmed(job.id) {
                    Button("확인 되돌리기") { model.undoOutputConfirmation(job.id) }.font(.caption)
                } else if job.state != .canceled && job.state != .aborted && !model.documents.contains(where: { $0.manualFrontJob == job.id }) {
                    Button("출력물 확인 완료") { model.confirmOutput(job.id) }.font(.caption)
                        .help("종이가 모두 나온 것을 직접 확인했을 때 누르세요. 서버 작업은 변경하지 않습니다")
                }
            }
            if model.isOutputConfirmed(job.id), !job.state.isTerminal {
                Text("서버에는 아직 ‘\(job.state.title)’으로 남아 있습니다. 확인 표시는 이 앱에만 저장됩니다.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if !job.reasons.isEmpty, job.reasons != "none", job.reasons != "processing-to-stop-point" {
                DisclosureGroup("서버 상세 정보") {
                    Text(job.reasons).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                }.font(.caption)
            }
        }.padding(Spacing.m).contentCard()
    }
    private func color(_ state: PrintJobStatus.State) -> Color {
        switch state {
        case .aborted, .stopped, .held: .orange
        case .processing: .accentColor
        case .completed: .green
        default: .secondary
        }
    }
    private func symbol(_ state: PrintJobStatus.State) -> String {
        switch state {
        case .processing: "printer.fill"
        case .completed: "checkmark.circle"
        case .canceled: "xmark.circle"
        case .aborted, .stopped: "exclamationmark.triangle"
        default: "clock"
        }
    }
}
