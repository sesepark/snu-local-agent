import Foundation
import Observation

@MainActor
@Observable
final class RecordingWorkspaceState {
    var isTranscribing: Bool = false
    var transcriptionDetail: String = "녹음 파일을 선택하면 설정한 음성 인식과 화자 구분을 시작합니다."
    var recordingStatus: String? = nil
    var transcriptionStep: Int = 0
    var transcriptionETA: TimeInterval? = nil
    var transcriptionText: String = ""
    var transcriptionError: String? = nil
    var mostRecentRecording: URL? = nil
    var recordings: [RecordingItem] = []
    var recordingLibraryStatus: String = "녹음 보관함을 불러오는 중"
    var downloadingRecordingIDs: Set<RecordingItem.ID> = []
    var selectedRecordingID: RecordingItem.ID? = nil
    var selectedTranscriptRunID: UUID? = nil
    var selectedOrganizationRunID: UUID? = nil
    var transcribingRecordingID: RecordingItem.ID? = nil
    var isOrganizingTranscript: Bool = false
    var organizationDetail: String = ""
    var organizationError: String? = nil
    var organizationETA: TimeInterval? = nil
    var processingQueue: [ProcessingQueueItem] = []
    var activeProcessingItemID: UUID? = nil
    var mediaURLText: String = ""
    var isImportingMedia: Bool = false
    var mediaImportStatus: String = ""
    var mediaImportError: String? = nil
}
