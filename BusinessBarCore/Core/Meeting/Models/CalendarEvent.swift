import EventKit
import Foundation

public struct CalendarEvent: Identifiable, Hashable {
    public let id: String
    public let title: String
    public let startDate: Date
    public let endDate: Date
    public let location: String?
    public let notes: String?
    public let url: URL?
    public let calendar: MBCalendar
    public let organizer: String?
    public let attendees: [String]
    public let isAllDay: Bool
    public let status: EventStatus
    /// For a recurring event, the original start of this occurrence
    /// (EventKit) or the instance's original start (Google, falling back to
    /// startDate when the instance omits it). Occurrences of one series
    /// share `id`, so this field is what tells two of them apart.
    public let occurrenceDate: Date?
    /// True when the event belongs to a recurring series, even when this
    /// instance is an edited exception. Exceptions keep the series id (both
    /// backends), so identity alone cannot spot them.
    public let isRecurring: Bool
    /// The signed-in user's own RSVP state on this event. `.pending` means
    /// an invitation is waiting for an answer. Events without attendee
    /// records (personal calendars) report `.accepted`, not `.pending`, so
    /// they never trigger invitation popups.
    public let myRSVPStatus: RSVPStatus
    /// When the event was created in its source calendar. This is the only
    /// honest answer to "is this event new": the app's own first-seen
    /// timestamp says when this run happened to fetch it, which is the whole
    /// fetch horizon on a cold start. Backends fill it from EventKit's
    /// `creationDate` and Google's `created`, and recurring occurrences
    /// carry the series creation, so an occurrence of a months-old series
    /// never looks new. `nil` means the backend did not report it, and such
    /// an event never counts as recently added.
    public let creationDate: Date?

    public var duration: TimeInterval {
        endDate.timeIntervalSince(startDate)
    }

    public var isHappening: Bool {
        let now = Date()
        return now >= startDate && now <= endDate
    }

    public var meetingLink: URL? {
        MeetingLinkDetector.detectMeetingLink(in: self)
    }

    public enum EventStatus: String, Codable {
        case none
        case tentative
        case confirmed
        case canceled
    }

    /// Mirror of EKParticipantStatus restricted to the values the RSVP flow
    /// needs. `unknown` keeps provider-agnostic events out of invite prompts.
    public enum RSVPStatus: String, Codable, Hashable {
        case unknown
        case pending
        case accepted
        case declined
        case tentative
    }

    /// Memberwise init for non-EventKit backends (e.g. Google Calendar).
    public init(
        id: String,
        title: String,
        startDate: Date,
        endDate: Date,
        location: String?,
        notes: String?,
        url: URL?,
        calendar: MBCalendar,
        organizer: String?,
        attendees: [String],
        isAllDay: Bool = false,
        status: EventStatus = .confirmed,
        myRSVPStatus: RSVPStatus = .accepted,
        occurrenceDate: Date? = nil,
        isRecurring: Bool = false,
        creationDate: Date? = nil
    ) {
        self.id = id
        self.title = title
        self.startDate = startDate
        self.endDate = endDate
        self.location = location
        self.notes = notes
        self.url = url
        self.calendar = calendar
        self.organizer = organizer
        self.attendees = attendees
        self.isAllDay = isAllDay
        self.status = status
        self.myRSVPStatus = myRSVPStatus
        self.occurrenceDate = occurrenceDate
        self.isRecurring = isRecurring
        self.creationDate = creationDate
    }

    public init(from ekEvent: EKEvent, calendar: MBCalendar) {
        // eventIdentifier is nil until EventKit persists the event; an
        // unsaved in-memory event must not trap the mapping.
        self.id = ekEvent.eventIdentifier ?? UUID().uuidString
        self.title = ekEvent.title ?? "Untitled Event"
        self.startDate = ekEvent.startDate
        self.endDate = ekEvent.endDate
        self.location = ekEvent.location
        self.notes = ekEvent.notes
        self.url = ekEvent.url
        self.calendar = calendar
        self.organizer = ekEvent.organizer?.name
        self.attendees = ekEvent.attendees?.compactMap { $0.name } ?? []
        self.isAllDay = ekEvent.isAllDay
        self.occurrenceDate = ekEvent.occurrenceDate
        self.isRecurring = ekEvent.hasRecurrenceRules || ekEvent.isDetached
        // Series-level creation: every occurrence of one series reports the
        // same date, so recency stays a property of the series.
        self.creationDate = ekEvent.creationDate

        switch ekEvent.status {
        case .none:
            self.status = .none
        case .tentative:
            self.status = .tentative
        case .confirmed:
            self.status = .confirmed
        case .canceled:
            self.status = .canceled
        @unknown default:
            self.status = .none
        }

        // The current user's own attendance record carries their RSVP state.
        // Events with no attendee list are personal entries, treated as
        // accepted so they never look like unanswered invitations.
        self.myRSVPStatus = Self.rsvpStatus(of: ekEvent)
    }

    private static func rsvpStatus(of ekEvent: EKEvent) -> RSVPStatus {
        guard let me = ekEvent.attendees?.first(where: { $0.isCurrentUser }) else {
            return .accepted
        }
        return rsvpStatus(of: me.participantStatus)
    }

    /// Maps a participant status onto the RSVP state. Own function so the
    /// mapping is testable directly: EKParticipant instances cannot be
    /// constructed outside a real event store.
    static func rsvpStatus(of status: EKParticipantStatus) -> RSVPStatus {
        switch status {
        case .pending: return .pending
        case .accepted: return .accepted
        case .declined: return .declined
        case .tentative: return .tentative
        default: return .unknown
        }
    }
}
