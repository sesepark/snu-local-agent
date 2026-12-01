import Foundation

/// EventKit events are appointments unless their own title explicitly names a
/// deadline. A meeting ending yesterday must not become an unfinished task.
enum CalendarEntryPolicy {
    static func isDeadlineTitle(_ title: String) -> Bool {
        let compact = title.replacingOccurrences(of: " ", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        return compact.hasSuffix("마감") || compact.hasSuffix("마감일") || compact.contains("제출마감") || compact.contains("신청마감")
    }
    static func isAppointment(_ item: ClassifiedItem) -> Bool {
        item.sourceItem.source == SourceName.calendar && !isDeadlineTitle(item.sourceItem.subject)
    }
}
