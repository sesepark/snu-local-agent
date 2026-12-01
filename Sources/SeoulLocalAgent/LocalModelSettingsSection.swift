import SwiftUI

/// 설정 › 브리핑 안에서 브리핑 분류에 쓸 이 Mac의 모델을 정하는 자리.
///
/// 기본값은 `MachineCapability`가 고른 모델이다. 메모리가 작은 Mac에서는 자동 선택 목록의
/// 어느 것도 메모리 절반에 들어가지 않으므로, 더 작은 모델을 사람이 직접 고를 길이 있어야
/// 한다. 고른 이름은 `AppConfig.preferredModelOverride`가 읽는다.
struct LocalModelSettingsSection: View {
    /// 비워 두면 기계를 따라간다. 이름을 적으면 그 선택이 이긴다.
    @AppStorage("preferredLocalModel") private var preferredLocalModel = ""

    var body: some View {
        Section("브리핑 모델 (이 Mac)") {
            LabeledContent("이 Mac", value: MachineCapability.current.summary).font(.caption)
            LabeledContent("지금 쓰는 모델", value: AppConfig.model).font(.caption)
            TextField("직접 지정", text: $preferredLocalModel, prompt: Text("비워 두면 이 Mac에 맞춰 고릅니다"))

            // 한국어 공지와 메일이 입력의 대부분이라, 한국어로 학습된 모델을 쓰고 싶다는
            // 선택에는 근거가 있다. 자동 선택이 MoE만 고르는 이유는 속도라, 이 선택은
            // 사용자가 직접 눌러야만 켜진다.
            VStack(alignment: .leading, spacing: 6) {
                Text("국산 모델로 바꾸기").font(.caption).bold()
                ForEach(LocalModelCatalog.koreanEntries) { entry in
                    let fits = entry.gigabytes <= MachineCapability.current.modelBudgetGigabytes
                    HStack(spacing: 8) {
                        Button(entry.tag) { preferredLocalModel = entry.tag }
                            .buttonStyle(.link)
                            .disabled(!fits)
                        Text("\(String(format: "%.1f", entry.gigabytes))GB · \(entry.summary)")
                            .font(.caption2)
                            .foregroundStyle(fits ? .secondary : .tertiary)
                    }
                }
                Text("고른 뒤 터미널에서 `ollama pull <태그>`를 한 번 실행해야 합니다. 이 Mac에 버거운 것은 흐리게 둡니다.")
                    .font(.caption2).foregroundStyle(.secondary)
            }

            Text("가중치가 물리 메모리의 절반을 넘으면 실패하는 대신 **조용히 느려지기만** 하므로, 기본값은 그 선을 넘지 않는 가장 큰 모델입니다. 여기에 Ollama 태그를 적으면 그 판단을 덮어씁니다. 받아 두지 않은 이름을 적으면 브리핑이 시작할 때 그렇게 말합니다. 메일·공지 본문은 이 Mac을 떠나지 않습니다.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
