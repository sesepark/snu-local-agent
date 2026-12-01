import SwiftUI

/// Render the same imposed PDF that will be sent, including range, N-up, rotation and grayscale.
struct DuplexDocumentIllustration: View {
    @ObservedObject var model: PrintModel
    let document: PrintModel.Document
    let reverse: Bool
    let rotate: Bool
    let blankFaceUp: Bool
    @State private var stackIndex = 0
    @State private var frontImage: CGImage?
    @State private var backImage: CGImage?
    @State private var showsUnderside = false
    @State private var isRendering = false

    private var faces: Int {
        document.composed?.sheets ?? PrintComposition.sheetCount(
            pages: PrintComposition.selectedPages(count: document.pageCount, range: document.pageRange).count,
            numberUp: document.printOptions.numberUp)
    }
    private var plan: DuplexSheetPlan { DuplexSheetPlan(faces: faces, copies: document.printOptions.copies) }
    private var index: Int { min(stackIndex, max(0, plan.count - 1)) }
    private var front: Int? { plan.front(at: index, reverse: reverse) }
    private var back: Int? { plan.back(at: index, reverse: reverse) }
    private var key: String { "\(document.id)|\(document.previewSignature)|\(document.composed?.url.path ?? "")|\(index)|\(reverse)" }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack {
                Label("내 문서로 보는 종이 방향", systemImage: "doc.richtext").font(.headline)
                Spacer()
                Button { stackIndex = max(0, index - 1) } label: { Image(systemName: "chevron.left") }
                    .disabled(index == 0).accessibilityLabel("이전 종이")
                Text("위에서 \(index + 1) / \(max(1, plan.count))장").font(.caption).monospacedDigit()
                Button { stackIndex = min(plan.count - 1, index + 1) } label: { Image(systemName: "chevron.right") }
                    .disabled(index + 1 >= plan.count).accessibilityLabel("다음 종이")
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 16) { stages }
                VStack(spacing: 20) { stages }
            }
            if isRendering {
                Label("현재 설정으로 종이 이미지를 갱신하는 중…", systemImage: "hourglass").font(.caption)
            } else if document.composed == nil {
                Text(document.pdf == nil ? "파일을 추가하면 예시 대신 실제 문서 이미지로 표시됩니다." : "미리보기를 준비하면 현재 문서 이미지가 나타납니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("화면의 번호는 모아찍기 후의 면 번호입니다. 좌우 버튼으로 재급지할 종이 한 장씩 확인하세요.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .task(id: key) { await render() }
        .onChange(of: plan.count) { _, count in stackIndex = min(stackIndex, max(0, count - 1)) }
        .onChange(of: reverse) { _, _ in stackIndex = 0 }
    }

    @ViewBuilder private var stages: some View {
        VStack(spacing: 8) {
            Text("① 이미 출력한 앞면").font(.caption).bold()
            page(frontImage, blank: false)
            Text("\(front.map { "면 \($0 + 1)" } ?? "문서 준비 중") · 출력물에서 이 그림을 찾으세요")
                .font(.caption2).multilineTextAlignment(.center)
        }.frame(width: 180)
        VStack(spacing: 8) {
            Text("② 뒤집어 트레이에 넣기").font(.caption).bold()
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 12).fill(.gray.opacity(0.18))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(.secondary, lineWidth: 2))
                    .frame(width: 176, height: 62).offset(y: 12)
                VStack(spacing: 0) {
                    Image(systemName: "arrow.up").font(.title2).foregroundStyle(Color.accentColor)
                    page(frontImage, blank: showsUnderside ? !blankFaceUp : blankFaceUp)
                        .rotation3DEffect(.degrees(18), axis: (x: 1, y: 0, z: 0))
                }
            }.frame(height: 244)
            Text("TOP 끝 → 프린터 안쪽").font(.caption).bold().foregroundStyle(Color.accentColor)
            Button(showsUnderside ? "위에서 보는 모습" : "뒤집힌 아래면 확인") {
                showsUnderside.toggle()
            }.font(.caption)
            Text(showsUnderside ? "아래면을 확인하는 그림입니다" : (blankFaceUp ? "위: 빈 면 / 아래: 내 문서 앞면" : "위: 내 문서 앞면 / 아래: 빈 면"))
                .font(.caption2).multilineTextAlignment(.center)
        }.frame(width: 180)
        VStack(spacing: 8) {
            Text("③ 이 종이에 인쇄될 뒷면").font(.caption).bold()
            page(backImage, blank: back == nil)
                .rotationEffect(.degrees(rotate ? 180 : 0))
            Text(back.map { "면 \($0 + 1)\(rotate ? " · 180° 회전" : "")" } ?? "마지막 홀수 면 · 뒷면은 비워 둡니다")
                .font(.caption2).multilineTextAlignment(.center)
        }.frame(width: 180)
    }

    private func page(_ image: CGImage?, blank: Bool) -> some View {
        ZStack(alignment: .top) {
            Rectangle().fill(.white)
            if !blank, let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit().padding(6)
            } else if blank {
                Text("빈 면").foregroundStyle(.gray).font(.headline).frame(maxHeight: .infinity)
            } else {
                Image(systemName: "doc.text").font(.largeTitle).foregroundStyle(.gray).frame(maxHeight: .infinity)
            }
            Rectangle().fill(Color.accentColor).frame(height: 4)
        }
        .frame(width: 150, height: 212)
        .overlay(Rectangle().stroke(.gray.opacity(0.6)))
        .shadow(color: .black.opacity(0.2), radius: 3, x: 2, y: 3)
        .accessibilityLabel(blank ? "인쇄할 빈 면" : "현재 문서의 실제 인쇄 이미지")
    }

    private func render() async {
        frontImage = nil
        backImage = nil
        guard let url = document.composed?.url, let front else { isRendering = false; return }
        isRendering = true
        let back = back
        let grayscale = document.printOptions.grayscale
        let images = await Task.detached(priority: .userInitiated) {
            let frontImage = PrintPreviewRenderer.render(url, sheet: front, grayscale: grayscale, maxPixel: 480)
            let backImage = back.flatMap { PrintPreviewRenderer.render(url, sheet: $0, grayscale: grayscale, maxPixel: 480) }
            return (frontImage, backImage)
        }.value
        guard !Task.isCancelled else { return }
        frontImage = images.0
        backImage = images.1
        isRendering = false
    }
}
