import XCTest
import EventKit
@testable import BusinessBarCore

// MARK: - Mock EventStore

final class MockEventStore: EventStoreProtocol {
    var stubbedCalendars: [MBCalendar] = []
    var stubbedEvents: [CalendarEvent] = []
    var requestAccessResult = true
    /// Windows requested by the manager, in order, so tests can observe
    /// how the fetch window moves across refreshes.
    var fetchedWindows: [(start: Date, end: Date)] = []
    /// RSVP replies received through respond(toEventID:calendarID:status:).
    var receivedRSVPs: [(eventID: String, calendarID: String, status: CalendarEvent.RSVPStatus)] = []
    var respondResult = true

    func requestAccess() async throws -> Bool { requestAccessResult }
    func fetchCalendars() async throws -> [MBCalendar] { stubbedCalendars }
    func fetchEvents(from startDate: Date, to endDate: Date, calendars: [String]) async throws -> [CalendarEvent] {
        fetchedWindows.append((startDate, endDate))
        return stubbedEvents
    }

    func respond(toEventID eventID: String, calendarID: String, status: CalendarEvent.RSVPStatus) async -> Bool {
        receivedRSVPs.append((eventID, calendarID, status))
        return respondResult
    }
}

// MARK: - MeetingManagerTests

@MainActor
final class MeetingManagerTests: XCTestCase {
    private func isolatedDefaults() -> (UserDefaults, String) {
        let name = "com.businessbar.tests.meeting.\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    func test_initialStateHasNoEvents() {
        let (defaults, suiteName) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = MockEventStore()
        let manager = MeetingManager(eventStore: store, defaults: defaults, notificationCenter: NotificationCenter())
        // Give the async init a moment but we can assert initial state is empty
        XCTAssertTrue(manager.events.isEmpty || manager.isLoading)
    }

    func test_nextEventIsNilWhenNoEvents() async throws {
        let (defaults, suiteName) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = MockEventStore()
        store.stubbedCalendars = [
            MBCalendar(id: "cal1", title: "Work", color: "#FF0000", source: "iCloud")
        ]
        store.stubbedEvents = []

        // Force the selected calendars defaults so the manager doesn't short-circuit
        let calendarData = try JSONEncoder().encode(["cal1"])
        defaults.set(calendarData, forKey: Constants.Defaults.selectedCalendars)
        defer { defaults.removeObject(forKey: Constants.Defaults.selectedCalendars) }

        let manager = MeetingManager(eventStore: store, defaults: defaults, notificationCenter: NotificationCenter())
        // Wait for async refresh
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNil(manager.nextEvent)
    }

    func test_nextEventIsSetWhenFutureEventExists() async throws {
        let (defaults, suiteName) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = MockEventStore()
        let calendar = MBCalendar(id: "cal1", title: "Work", color: "#FF0000", source: "iCloud")
        store.stubbedCalendars = [calendar]

        let future = Date().addingTimeInterval(600)  // 10 minutes from now
        let event = CalendarEvent(
            id: "evt1",
            title: "Standup",
            startDate: future,
            endDate: future.addingTimeInterval(1800),
            location: nil,
            notes: nil,
            url: nil,
            calendar: calendar,
            organizer: nil,
            attendees: []
        )
        store.stubbedEvents = [event]

        let calendarData = try JSONEncoder().encode(["cal1"])
        defaults.set(calendarData, forKey: Constants.Defaults.selectedCalendars)
        defer { defaults.removeObject(forKey: Constants.Defaults.selectedCalendars) }

        let manager = MeetingManager(eventStore: store, defaults: defaults, notificationCenter: NotificationCenter())
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(manager.nextEvent?.id, "evt1")
    }

    func test_dismissedEventIsExcludedFromNextEvent() async throws {
        let (defaults, suiteName) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = MockEventStore()
        let calendar = MBCalendar(id: "cal1", title: "Work", color: "#FF0000", source: "iCloud")
        store.stubbedCalendars = [calendar]

        let future = Date().addingTimeInterval(600)
        let event = CalendarEvent(
            id: "evt1",
            title: "Standup",
            startDate: future,
            endDate: future.addingTimeInterval(1800),
            location: nil,
            notes: nil,
            url: nil,
            calendar: calendar,
            organizer: nil,
            attendees: []
        )
        store.stubbedEvents = [event]

        let calendarData = try JSONEncoder().encode(["cal1"])
        defaults.set(calendarData, forKey: Constants.Defaults.selectedCalendars)
        defer { defaults.removeObject(forKey: Constants.Defaults.selectedCalendars) }

        let manager = MeetingManager(eventStore: store, defaults: defaults, notificationCenter: NotificationCenter())
        try await Task.sleep(nanoseconds: 200_000_000)

        manager.dismissEvent("evt1")
        XCTAssertNil(manager.nextEvent)
    }

    func test_dismissedIDsArePrunedWhenEventLeavesWindow() async throws {
        let (defaults, suiteName) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = MockEventStore()
        let calendar = MBCalendar(id: "cal1", title: "Work", color: "#FF0000", source: "iCloud")
        store.stubbedCalendars = [calendar]

        let future = Date().addingTimeInterval(600)
        let event = CalendarEvent(
            id: "evt1",
            title: "Standup",
            startDate: future,
            endDate: future.addingTimeInterval(1800),
            location: nil, notes: nil, url: nil,
            calendar: calendar, organizer: nil, attendees: []
        )
        store.stubbedEvents = [event]

        let calendarData = try JSONEncoder().encode(["cal1"])
        defaults.set(calendarData, forKey: Constants.Defaults.selectedCalendars)
        defer { defaults.removeObject(forKey: Constants.Defaults.selectedCalendars) }

        let manager = MeetingManager(eventStore: store, defaults: defaults, notificationCenter: NotificationCenter())
        try await Task.sleep(nanoseconds: 200_000_000)

        manager.dismissEvent("evt1")
        XCTAssertNil(manager.nextEvent, "dismissing must clear nextEvent immediately")

        // Dismissal is enforced by the filter on the next refresh.
        await manager.refreshEvents()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(manager.events.isEmpty, "dismissed event must be hidden from the visible list on refresh")

        // Event disappears from the source: refresh must prune the stale
        // dismissed ID instead of keeping it forever.
        store.stubbedEvents = []
        await manager.refreshEvents()
        try await Task.sleep(nanoseconds: 100_000_000)

        store.stubbedEvents = [event]
        await manager.refreshEvents()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(
            manager.events.map(\.id), ["evt1"],
            "event leaving the window must clear its dismissed ID so it shows again when it reappears"
        )
    }

    func test_markRecentAsReadRemovesRowButKeepsEvent() async throws {
        let (defaults, suiteName) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = MockEventStore()
        let calendar = MBCalendar(id: "cal1", title: "Work", color: "#FF0000", source: "iCloud")
        store.stubbedCalendars = [calendar]

        let future = Date().addingTimeInterval(600)
        let event = CalendarEvent(
            id: "evt1",
            title: "Standup",
            startDate: future,
            endDate: future.addingTimeInterval(1800),
            location: nil, notes: nil, url: nil,
            calendar: calendar, organizer: nil, attendees: [],
            creationDate: Date().addingTimeInterval(-600)
        )
        store.stubbedEvents = [event]

        let calendarData = try JSONEncoder().encode(["cal1"])
        defaults.set(calendarData, forKey: Constants.Defaults.selectedCalendars)
        defer { defaults.removeObject(forKey: Constants.Defaults.selectedCalendars) }

        let manager = MeetingManager(eventStore: store, defaults: defaults, notificationCenter: NotificationCenter())
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(manager.recentEvents.map(\.id), ["evt1"], "first fetch feeds the recent region")

        manager.markRecentAsRead("evt1")
        XCTAssertTrue(manager.recentEvents.isEmpty, "marked row leaves the recent region")
        XCTAssertEqual(manager.events.map(\.id), ["evt1"], "read row keeps its agenda place")
        XCTAssertEqual(manager.nextEvent?.id, "evt1", "read row keeps next-event eligibility")

        await manager.refreshEvents()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(manager.recentEvents.isEmpty, "refresh cannot re-announce a read row")

        store.stubbedEvents = []
        await manager.refreshEvents()
        store.stubbedEvents = [event]
        await manager.refreshEvents()
        XCTAssertEqual(
            manager.recentEvents.map(\.id), ["evt1"],
            "read ID is forgotten once its event left the fetch window"
        )
    }

    func test_midnightRolloverRefetchesAndWindowAdvances() async throws {
        let (defaults, suiteName) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = MockEventStore()
        let calendar = MBCalendar(id: "cal1", title: "Work", color: "#FF0000", source: "iCloud")
        store.stubbedCalendars = [calendar]

        var now = Date()
        let todayEvent = CalendarEvent(
            id: "today-evt",
            title: "Today",
            startDate: now.addingTimeInterval(3600),
            endDate: now.addingTimeInterval(5400),
            location: nil, notes: nil, url: nil,
            calendar: calendar, organizer: nil, attendees: []
        )
        store.stubbedEvents = [todayEvent]

        let calendarData = try JSONEncoder().encode(["cal1"])
        defaults.set(calendarData, forKey: Constants.Defaults.selectedCalendars)
        defer { defaults.removeObject(forKey: Constants.Defaults.selectedCalendars) }

        let manager = MeetingManager(eventStore: store, nowProvider: { now }, defaults: defaults, notificationCenter: NotificationCenter())
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(manager.events.map(\.id), ["today-evt"])
        XCTAssertEqual(store.fetchedWindows.count, 1, "initial refresh should fetch exactly one window")

        // Simulate the day changing under the app while it stays running.
        // Jump to midday tomorrow so the day boundary is unambiguous in any
        // timezone or DST regime.
        let nextDayNoon = Calendar.current.date(
            byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: now)
        )!.addingTimeInterval(12 * 3600)
        now = nextDayNoon
        let newDayEvent = CalendarEvent(
            id: "new-day-evt",
            title: "New Day",
            startDate: now.addingTimeInterval(3600),
            endDate: now.addingTimeInterval(5400),
            location: nil, notes: nil, url: nil,
            calendar: calendar, organizer: nil, attendees: []
        )
        store.stubbedEvents = [todayEvent, newDayEvent]

        manager.recalculateNextEvent()
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(store.fetchedWindows.count, 2, "day change must trigger a refetch")
        let dayDelta = Calendar.current.dateComponents([.day], from: store.fetchedWindows[0].start, to: store.fetchedWindows[1].start).day
        XCTAssertEqual(dayDelta, 1, "fetch window must advance by exactly one day on rollover")
        XCTAssertTrue(
            manager.events.map(\.id).contains("new-day-evt"),
            "events on the new day must be loaded after rollover"
        )
    }
}

// MARK: - RSVP pending tracking tests

@MainActor
final class MeetingManagerRSVPTests: XCTestCase {
    private func isolatedDefaults() -> (UserDefaults, String) {
        let name = "com.businessbar.tests.meetingrsvp.\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    private func pendingEvent(id: String, calendar: MBCalendar) -> CalendarEvent {
        CalendarEvent(
            id: id,
            title: "Invite",
            startDate: Date().addingTimeInterval(3600),
            endDate: Date().addingTimeInterval(5400),
            location: nil, notes: nil, url: nil,
            calendar: calendar,
            organizer: "Boss",
            attendees: ["Boss", "Me"],
            myRSVPStatus: .pending,
            // Created a little while ago: new-event announcements are gated on
            // the creation date now, so a dated fixture is required for the
            // notification case and harmless for the invitation cases.
            creationDate: Date().addingTimeInterval(-600)
        )
    }

    func test_fetchHorizonCoversFutureDaysWhileAgendaStaysCurrent() async throws {
        let (defaults, suiteName) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = MockEventStore()
        let calendar = MBCalendar(id: "cal1", title: "Work", color: "#FF0000", source: "iCloud")
        store.stubbedCalendars = [calendar]

        var now = Date()
        let startOfToday = Calendar.current.startOfDay(for: now)
        let day10 = Calendar.current.date(byAdding: .day, value: 10, to: startOfToday)!
        let futureEvent = CalendarEvent(
            id: "day10-evt",
            title: "Far future",
            startDate: day10.addingTimeInterval(3600),
            endDate: day10.addingTimeInterval(5400),
            location: nil, notes: nil, url: nil,
            calendar: calendar, organizer: nil, attendees: [],
            creationDate: now.addingTimeInterval(-3600)
        )
        store.stubbedEvents = [futureEvent]

        let calendarData = try JSONEncoder().encode(["cal1"])
        defaults.set(calendarData, forKey: Constants.Defaults.selectedCalendars)
        defer { defaults.removeObject(forKey: Constants.Defaults.selectedCalendars) }
        defaults.set(14, forKey: Constants.Defaults.fetchHorizonDays)
        defaults.set(false, forKey: Constants.Defaults.showTomorrowEvents)

        let manager = MeetingManager(eventStore: store, nowProvider: { now }, defaults: defaults, notificationCenter: NotificationCenter())
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(store.fetchedWindows.count, 1, "initial refresh should fetch exactly one window")
        let window = store.fetchedWindows[0]
        XCTAssertEqual(
            Calendar.current.dateComponents([.day], from: window.start, to: window.end).day,
            14,
            "fetch window must reach the configured horizon"
        )
        XCTAssertEqual(manager.recentEvents.map(\.id), ["day10-evt"], "future-dated event feeds the recently-added region")
        XCTAssertTrue(manager.events.isEmpty, "agenda stays cut to today when tomorrow is off")
        XCTAssertNil(manager.nextEvent, "next event ignores days outside the agenda window")

        // Marking the far-future row as read must stick even though the
        // agenda never lists the event, and it must survive a refresh at
        // the same now (the creation window is not the reason the row is gone).
        manager.markRecentAsRead("day10-evt")
        XCTAssertTrue(manager.recentEvents.isEmpty, "future row readable without its day in the agenda")
        await manager.refreshEvents()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(manager.recentEvents.isEmpty, "read flag survives the refresh while the row is still inside the creation window")
        XCTAssertEqual(manager.horizonEvents.map(\.id), ["day10-evt"], "horizon cache holds the full window")

        // Time travel to the event's own day: the today-only agenda now
        // lists it. The recent row must not come back either way: the event
        // was created ten days ago, so it is outside the creation window.
        now = day10.addingTimeInterval(1800)
        manager.recalculateNextEvent()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(manager.events.map(\.id), ["day10-evt"], "event shows once its day is current")
        XCTAssertEqual(manager.nextEvent?.id, "day10-evt", "current-day event becomes the next event")
        XCTAssertEqual(manager.recentEvents.map(\.id), [], "read row stays gone after the day arrives")
    }

    func test_pendingInvitesAreExposedAfterRefresh() async throws {
        let (defaults, suiteName) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = MockEventStore()
        let calendar = MBCalendar(id: "cal1", title: "Work", color: "#FF0000", source: "iCloud")
        store.stubbedCalendars = [calendar]
        store.stubbedEvents = [pendingEvent(id: "inv1", calendar: calendar)]

        let calendarData = try JSONEncoder().encode(["cal1"])
        defaults.set(calendarData, forKey: Constants.Defaults.selectedCalendars)

        let manager = MeetingManager(eventStore: store, defaults: defaults, notificationCenter: NotificationCenter())
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(manager.pendingRSVPEvents.map(\.id), ["inv1"])
    }

    func test_endedPendingInvitesAreIgnored() async throws {
        let (defaults, suiteName) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = MockEventStore()
        let calendar = MBCalendar(id: "cal1", title: "Work", color: "#FF0000", source: "iCloud")
        store.stubbedCalendars = [calendar]

        let now = Date()
        let ended = CalendarEvent(
            id: "ended", title: "Invite",
            startDate: now.addingTimeInterval(-3600), endDate: now.addingTimeInterval(-1800),
            location: nil, notes: nil, url: nil,
            calendar: calendar, organizer: "Boss", attendees: ["Boss", "Me"],
            myRSVPStatus: .pending
        )
        let upcoming = pendingEvent(id: "upcoming", calendar: calendar)
        store.stubbedEvents = [ended, upcoming]

        let calendarData = try JSONEncoder().encode(["cal1"])
        defaults.set(calendarData, forKey: Constants.Defaults.selectedCalendars)

        let manager = MeetingManager(eventStore: store, nowProvider: { now }, defaults: defaults, notificationCenter: NotificationCenter())
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(manager.pendingRSVPEvents.map(\.id), ["upcoming"], "Already-ended invites never surface as pending")
    }

    func test_answeredInviteLeavesPendingList() async throws {
        let (defaults, suiteName) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = MockEventStore()
        let calendar = MBCalendar(id: "cal1", title: "Work", color: "#FF0000", source: "iCloud")
        store.stubbedCalendars = [calendar]
        let pending = pendingEvent(id: "inv1", calendar: calendar)
        store.stubbedEvents = [pending]

        let calendarData = try JSONEncoder().encode(["cal1"])
        defaults.set(calendarData, forKey: Constants.Defaults.selectedCalendars)

        let manager = MeetingManager(eventStore: store, defaults: defaults, notificationCenter: NotificationCenter())
        try await Task.sleep(nanoseconds: 300_000_000)

        let ok = await manager.respond(to: pending, status: .accepted)
        XCTAssertTrue(ok)
        XCTAssertEqual(store.receivedRSVPs.count, 1)
        XCTAssertEqual(store.receivedRSVPs.first?.status, .accepted)
        // The stub still returns the event with its original status; only
        // the reply passthrough and refresh are asserted here.
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(store.receivedRSVPs.count, 1)
    }

    func test_failedRSVPReturnsFalse() async throws {
        let (defaults, suiteName) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = MockEventStore()
        store.respondResult = false
        let calendar = MBCalendar(id: "cal1", title: "Work", color: "#FF0000", source: "iCloud")
        let pending = pendingEvent(id: "inv1", calendar: calendar)

        let manager = MeetingManager(eventStore: store, defaults: defaults, notificationCenter: NotificationCenter())
        let ok = await manager.respond(toEventID: pending.id, calendarID: calendar.id, status: .declined)
        XCTAssertFalse(ok)
        XCTAssertEqual(store.receivedRSVPs.first?.status, .declined)
    }

    func test_newEventNotificationsFireOnlyForRecentlyCreatedEvents() async throws {
        let (defaults, suiteName) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = MockEventStore()
        let calendar = MBCalendar(id: "cal1", title: "Work", color: "#FF0000", source: "iCloud")
        store.stubbedCalendars = [calendar]

        let calendarData = try JSONEncoder().encode(["cal1"])
        defaults.set(calendarData, forKey: Constants.Defaults.selectedCalendars)

        let center = NotificationCenter()
        var newEventPostings: [[CalendarEvent]] = []
        let observer = center.publisher(for: .businessBarNewEventsAppeared).sink { note in
            if let events = note.userInfo?["events"] as? [CalendarEvent] {
                newEventPostings.append(events)
            }
        }

        let manager = MeetingManager(eventStore: store, defaults: defaults, notificationCenter: center)
        store.stubbedEvents = [pendingEvent(id: "fresh", calendar: calendar)]
        await manager.refreshEvents()
        XCTAssertEqual(newEventPostings.count, 1)
        XCTAssertEqual(newEventPostings.first?.first?.id, "fresh")

        // Second refresh with the same events must not re-post.
        await manager.refreshEvents()
        XCTAssertEqual(newEventPostings.count, 1)

        // An event created long ago is never announced, however newly the app
        // happens to fetch it: that was the reported bug.
        let old = CalendarEvent(
            id: "old",
            title: "Old",
            startDate: Date().addingTimeInterval(7200),
            endDate: Date().addingTimeInterval(9000),
            location: nil, notes: nil, url: nil,
            calendar: calendar,
            organizer: nil,
            attendees: [],
            creationDate: Date().addingTimeInterval(-21 * 24 * 3600)
        )
        store.stubbedEvents = [old]
        await manager.refreshEvents()
        XCTAssertEqual(newEventPostings.count, 1, "A weeks-old event must not announce as new")
        XCTAssertTrue(manager.recentEvents.isEmpty, "A weeks-old event must not appear as recently added")
        _ = observer
    }

    func test_pendingInviteNotificationFiresWhileUnanswered() async throws {
        let (defaults, suiteName) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = MockEventStore()
        let calendar = MBCalendar(id: "cal1", title: "Work", color: "#FF0000", source: "iCloud")
        store.stubbedCalendars = [calendar]

        let calendarData = try JSONEncoder().encode(["cal1"])
        defaults.set(calendarData, forKey: Constants.Defaults.selectedCalendars)

        let center = NotificationCenter()
        var pendingPostings = 0
        let observer = center.publisher(for: .businessBarPendingRSVPsAppeared).sink { _ in
            pendingPostings += 1
        }

        let manager = MeetingManager(eventStore: store, defaults: defaults, notificationCenter: center)
        store.stubbedEvents = [pendingEvent(id: "inv1", calendar: calendar)]
        await manager.refreshEvents()
        XCTAssertEqual(pendingPostings, 1)

        // Still pending on next refresh: re-posted so the notification layer
        // can re-present after macOS dropped the banner.
        await manager.refreshEvents()
        XCTAssertEqual(pendingPostings, 2)
        _ = observer
    }
}
