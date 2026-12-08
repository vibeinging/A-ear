import AearCore
import AppKit
import EventKit
import Foundation

/// A local calendar meeting matched to a day's timeline (100% on-device via macOS EventKit).
struct CalendarMeeting: Equatable, Sendable {
    var title: String
    var startMS: Int64
    var endMS: Int64
    var attendees: [String]
}

/// Reads local macOS Calendar events (only after explicit user permission) to automatically label
/// timeline conversation cards with meeting titles and surface meeting attendees as 1-click speaker
/// suggestions. Zero network/cloud access.
final class CalendarContext: @unchecked Sendable {
    private let store = EKEventStore()

    var isAuthorized: Bool {
        let status = EKEventStore.authorizationStatus(for: .event)
        return status == .fullAccess || status == .authorized
    }

    func requestAccess() async -> Bool {
        if isAuthorized { return true }
        let status = EKEventStore.authorizationStatus(for: .event)
        if status == .denied || status == .restricted {
            await MainActor.run {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
                    NSWorkspace.shared.open(url)
                }
            }
            return false
        }
        do {
            return try await store.requestFullAccessToEvents()
        } catch {
            return false
        }
    }

    func meetings(onDay day: String) -> [CalendarMeeting] {
        guard isAuthorized else { return [] }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        guard let startOfDay = formatter.date(from: day),
              let endOfDay = Calendar.current.date(byAdding: .day, value: 1, to: startOfDay) else {
            return []
        }

        let predicate = store.predicateForEvents(withStart: startOfDay, end: endOfDay, calendars: nil)
        let events = store.events(matching: predicate)
        return events.compactMap { event in
            guard !event.isAllDay else { return nil }
            if event.status == .canceled { return nil }
            let title = (event.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return nil }

            let startMS = DayTime.milliseconds(of: event.startDate)
            let endMS = DayTime.milliseconds(of: event.endDate)
            guard endMS > startMS else { return nil }

            var names: [String] = []
            var seen = Set<String>()
            for participant in (event.attendees ?? []) {
                if participant.isCurrentUser { continue }
                let rawName = participant.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let display: String
                if !rawName.isEmpty {
                    display = rawName
                } else {
                    let email = participant.url.absoluteString.replacingOccurrences(of: "mailto:", with: "")
                    display = email.split(separator: "@").first.map(String.init) ?? ""
                }
                guard !display.isEmpty, !seen.contains(display) else { continue }
                seen.insert(display)
                names.append(display)
            }
            return CalendarMeeting(title: title, startMS: startMS, endMS: endMS, attendees: names)
        }
        .sorted { $0.startMS < $1.startMS }
    }

    /// Finds the calendar meeting best overlapping `conversation`.
    static func match(conversation: Conversation, in meetings: [CalendarMeeting]) -> CalendarMeeting? {
        guard !meetings.isEmpty else { return nil }
        let cStart = conversation.startMS
        let cEnd = max(conversation.endMS, cStart + 1)
        let cDur = Double(cEnd - cStart)

        var best: (meeting: CalendarMeeting, overlap: Int64)?
        for m in meetings {
            // Allow 3-minute grace around scheduled start/end for early/late meetings.
            let mStart = m.startMS - 180_000
            let mEnd = m.endMS + 180_000
            let overlap = min(cEnd, mEnd) - max(cStart, mStart)
            guard overlap > 0 else { continue }
            let ratio = Double(overlap) / cDur
            if overlap >= 60_000 || ratio >= 0.30 {
                if best == nil || overlap > best!.overlap {
                    best = (m, overlap)
                }
            }
        }
        return best?.meeting
    }
}
