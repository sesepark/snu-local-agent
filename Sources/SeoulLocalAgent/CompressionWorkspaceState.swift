import Foundation
import Observation

@MainActor
@Observable
final class CompressionWorkspaceState {
    var compressionItems: [CompressionItem] = []
    var selectedCompressionIDs: Set<CompressionItem.ID> = []
    var isCompressing: Bool = false
    var compressionStatus: String = "파일을 넣고 방식과 정도를 고르세요."
    var compressionETA: TimeInterval? = nil
    var compressionError: String? = nil
}
