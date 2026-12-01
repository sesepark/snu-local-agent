import Foundation
import Observation

@MainActor
@Observable
final class BriefingWorkspaceState {
    var phase: RunPhase = .idle
    var detail: String = "명시적 실행을 기다리고 있습니다."
    var briefingETA: TimeInterval? = nil
    var lastBriefing: DailyBriefing? = nil
    var todayEvents: [CalendarGlance] = []
    var errorMessage: String? = nil
    var briefingHealth: BriefingHealth = BriefingHealth.load()
    var isRunning: Bool = false
    var autoBriefingStatus: String = ""
}
