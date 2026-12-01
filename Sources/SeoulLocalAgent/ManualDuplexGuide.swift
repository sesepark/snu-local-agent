import SwiftUI

struct ManualDuplexGuide: View {
    @ObservedObject var model: PrintModel
    let document: PrintModel.Document
    var previewOnly = false
    @State private var confirmed = false
    @State private var reverse = true
    @State private var rotate = false
    @State private var blankFaceUp = true

    private var isSamsung: Bool {
        (document.manualPrinter ?? model.selectedPrinter).localizedCaseInsensitiveContains("C48")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            Label(previewOnly ? "수동 양면 · 인쇄 전 안내" : "수동 양면 · 2단계: 종이 다시 넣기", systemImage: "arrow.triangle.2.circlepath")
                .font(.headline)
            Text(previewOnly ? "① 앞면 인쇄 → ② 아래 그림대로 종이를 다시 넣기 → ③ 뒷면 인쇄 순서로 진행합니다. 먼저 넣는 종이는 새 종이이고, 아래 그림은 앞면 출력 후 다시 넣을 때의 모습입니다." : "앞면이 실제로 모두 나올 때까지 기다리세요. 이 파일의 종이만 모으고, 트레이의 새 종이는 잠시 빼 두세요.")
                .font(.callout)
            DuplexDocumentIllustration(model: model, document: document, reverse: reverse,
                                       rotate: rotate, blankFaceUp: blankFaceUp)
            if isSamsung {
                Text("Samsung C48x: 새로 인쇄할 빈 면이 위를 보게 넣습니다. 이미 인쇄된 앞면은 아래입니다.")
                    .font(.callout).bold()
                Link("제조사 용지 장착 안내", destination: URL(string: "https://support.hp.com/us-en/document/c05868524")!)
                    .font(.caption)
            } else {
                Toggle("이 프린터는 인쇄할 빈 면이 위로 향함", isOn: $blankFaceUp)
                    .onChange(of: blankFaceUp) { _, _ in confirmed = false }
            }
            Toggle("뒷면 순서를 역순으로 보내기", isOn: $reverse)
                .onChange(of: reverse) { _, _ in confirmed = false }
            Text(orderDescription).font(.caption).foregroundStyle(.secondary)
            Toggle("뒷면 내용을 180° 회전 (시험 출력에서 상하가 반대였을 때)", isOn: $rotate)
                .onChange(of: rotate) { _, _ in confirmed = false }
            Text("처음에는 ‘수동 양면 방향 시험’으로 2장만 확인하세요. TOP 화살표가 앞뒤 같은 쪽이고 1↔2, 3↔4가 한 장이면 맞습니다.")
                .font(.caption).foregroundStyle(.secondary)
            if !previewOnly {
            Toggle("앞면 출력이 끝났고, 그림대로 종이를 다시 넣었습니다", isOn: $confirmed)
            HStack {
                Button("상태 새로고침") { Task { await model.refresh() } }
                Button("종이 넣기 완료 · 뒷면 인쇄") {
                    confirmed = false
                    model.printBacks(document.id, reverse: reverse, rotate: rotate)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!confirmed || !model.canPrintBacks(document))
            }
            if !model.canPrintBacks(document) {
                Text("앞면 작업이 서버 큐에서 빠지고 같은 프린터가 준비되면 진행할 수 있습니다. 큐에서 사라져도 실제 종이가 모두 나왔는지 직접 확인하세요.")
                    .font(.caption).foregroundStyle(.orange)
            }
            } else {
                Text("안내 미리보기입니다. 앞면 인쇄 후 이 파일에 뒷면 인쇄 버튼이 나타납니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(Spacing.m)
        .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
        .disabled(model.isSending)
        .onAppear {
            reverse = document.manualReverse
            rotate = document.manualRotate
            blankFaceUp = document.manualBlankFaceUp
        }
        .onChange(of: reverse) { _, _ in saveFeed() }
        .onChange(of: rotate) { _, _ in saveFeed() }
        .onChange(of: blankFaceUp) { _, _ in saveFeed() }
    }

    private func saveFeed() {
        model.setManualFeed(for: document.id, reverse: reverse, rotate: rotate, blankFaceUp: blankFaceUp)
    }

    private var orderDescription: String {
        let faces = guideFaces
        let pages = ManualDuplex.pages(count: faces, copies: document.printOptions.copies, backs: true, reverse: reverse)
        let sample = pages.prefix(8).map { $0.map { String($0 + 1) } ?? "빈 면" }.joined(separator: " → ")
        return "뒷면 전송 순서: \(sample)\(pages.count > 8 ? " …" : ""). 모아찍기 후의 면 번호입니다. 이 순서와 트레이가 집는 종이 순서를 맞추세요."
    }
    private var guideFaces: Int {
        document.composed?.sheets ?? PrintComposition.sheetCount(
            pages: PrintComposition.selectedPages(count: document.pageCount, range: document.pageRange).count,
            numberUp: document.printOptions.numberUp)
    }
    private var frontStack: String {
        let pages = ManualDuplex.pages(count: guideFaces,
            copies: document.printOptions.copies, backs: false, reverse: reverse)
        let sample = pages.prefix(6).compactMap { $0.map { String($0 + 1) } }.joined(separator: " → ")
        return "앞면 \(sample)\(pages.count > 6 ? " …" : "")"
    }
}

/// Read-only instructions; printing remains an explicit action in the document row.
struct ManualDuplexGuideSheet: View {
    @ObservedObject var model: PrintModel
    let documentID: UUID?
    @Environment(\.dismiss) private var dismiss

    private var document: PrintModel.Document {
        if let actual = model.documents.first(where: { $0.id == documentID }) { return actual }
        var example = PrintModel.Document(source: URL(fileURLWithPath: "수동 양면 안내"))
        example.pageCount = 4
        example.printOptions.sides = .manualDuplex
        return example
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("수동 양면 인쇄 방법").font(.title2).bold()
                    Text(documentID == nil ? "4면 문서 · 종이 2장 기준 예시" : document.source.lastPathComponent)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                ManualDuplexGuide(model: model, document: document, previewOnly: true)
            }
            Text("닫은 뒤에도 각 파일의 ‘종이 넣는 방법 · 안내 다시 보기’에서 언제든 다시 열 수 있습니다.")
                .font(.caption).foregroundStyle(.secondary)
            Button("안내 확인 · 설정으로 돌아가기") { dismiss() }
                .buttonStyle(.borderedProminent)
        }
        .padding(Spacing.l)
        .frame(minWidth: 680, idealWidth: 820, minHeight: 680, idealHeight: 820)
    }
}
