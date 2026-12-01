import Foundation
import Observation

@MainActor
@Observable
final class CutoutWorkspaceState {
    var cutoutItems: [CutoutItem] = []
    var selectedCutoutIDs: Set<CutoutItem.ID> = []
    var isRemovingBackground: Bool = false
    var cutoutStatus: String = "사진을 넣으면 배경을 지웁니다."
    var cutoutError: String? = nil
}
