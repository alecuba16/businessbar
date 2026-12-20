import Foundation

/// Pure display-policy helper for the event list. Extracted from
/// MeetingManager so date-window, filter, and next-event rules can be
/// unit-tested without a store or UserDefaults side effects.
public enum EventDisplayPlanner {
    /// Fetch window for the current refresh: from the start of today to
    /// `horizonDays` calendar days ahead. `includeTomorrow` only sets the
    /// floor: the window covers at least two days with it on and one with it
    /// off, so a wide horizon never shrinks below what the legacy callers
    /// fetched. The agenda cut for the tomorrow toggle lives in the manager,
    /// not here.
    public static func fetchWindow(now: Date = Date(), includeTomorrow: Bool, horizonDays: Int = 1, calendar: Calendar = .current) -> (start: Date, end: Date) {
        let startOfToday = calendar.startOfDay(for: now)
        let days = includeTomorrow ? max(2, horizonDays) : max(1, horizonDays)
        let end = calendar.date(byAdding: .day, value: days, to: startOfToday)!
        return (startOfToday, end)
    }

    /// Applies dismissed-ID, declined-RSVP, and canceled-event visibility
    /// rules.
    public static func filter(
        _ events: [CalendarEvent],
        dismissedIDs: Set<String>,
        showDeclined: Bool
    ) -> [CalendarEvent] {
        events.filter { event in
            guard !dismissedIDs.contains(event.id) else { return false }
            if !showDeclined {
                if event.status == .canceled { return false }
                if event.myRSVPStatus == .declined { return false }
            }
            return true
        }
    }

    /// Whether an event belongs on the agenda for a day starting at
    /// `dayStart`. Two ways in: it starts during that day, or it already
    /// started and is still running. The second case is what a multi-day
    /// event needs: a full-day event that began yesterday, or an overnight
    /// block, is still today's business.
    ///
    /// Both the status-bar pick and the menu sections read this one rule.
    /// They used to disagree: the pick took every event starting before the
    /// agenda end, while the menu bucketed only events starting inside the
    /// day, so an event spanning days showed in the menu bar and vanished
    /// from the list.
    public static func isOnAgenda(
        _ event: CalendarEvent,
        dayStart: Date,
        dayEnd: Date
    ) -> Bool {
        event.startDate < dayEnd && event.endDate > dayStart
    }

    /// First non-dismissed event that has not ended yet.
    public static func nextEvent(
        from events: [CalendarEvent],
        dismissedIDs: Set<String> = [],
        now: Date = Date()
    ) -> CalendarEvent? {
        events.first { !dismissedIDs.contains($0.id) && $0.endDate > now }
    }

    /// Invitations still waiting for an answer. Already-ended events are
    /// ignored: replying to something in the past is noise, so a stale
    /// pending status on a past event never surfaces.
    public static func pendingInvites(
        from events: [CalendarEvent],
        now: Date = Date()
    ) -> [CalendarEvent] {
        events.filter { $0.myRSVPStatus == .pending && $0.endDate > now }
    }

    /// Events the app first saw within the recency window, newest first.
    /// Drives the menu's recently-added region. Input order is arbitrary;
    /// the returned order follows when each event was first observed.
    public static func recentEvents(
        firstSeen: [String: Date],
        from events: [CalendarEvent],
        now: Date = Date(),
        window: TimeInterval = 24 * 3600,
        limit: Int = 5
    ) -> [CalendarEvent] {
        let cutoff = now.addingTimeInterval(-window)
        return events
            .compactMap { event -> (event: CalendarEvent, seen: Date)? in
                guard let seen = firstSeen[event.id], seen >= cutoff else { return nil }
                return (event, seen)
            }
            .sorted { lhs, rhs in
                if lhs.seen != rhs.seen { return lhs.seen > rhs.seen }
                return lhs.event.startDate < rhs.event.startDate
            }
            .prefix(limit)
            .map(\.event)
    }
}
