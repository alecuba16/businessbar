import AppKit
import BusinessBarCore
import Combine
import Foundation
import UserNotifications
@testable import BusinessBar

/// RSVP surface scenarios: status-bar pending badge, the invitations menu
/// section with its inline answer submenu, the calendar fallback when a
/// backend cannot write, and the AppDelegate routing that wires notification
/// answers back into the meeting manager.
@MainActor
enum AppRSVPScenarios {
    static func run(_ context: CoverageContext) async throws {
        var failures: [String] = []
        await run("rsvp badge", failures: &failures) { try await statusBadge(context) }
        await run("time badge", failures: &failures) { try await timeChangeBadge(context) }
        await run("invite answers", failures: &failures) { try await inviteAnswers(context) }
        try context.expect(failures.isEmpty, failures.joined(separator: "\n"))
    }

    private static func run(_ name: String, failures: inout [String], body: @escaping () async throws -> Void) async {
        print("RUN: app rsvp \(name)")
        do {
            try await body()
            print("PASS: app rsvp \(name)")
        } catch {
            failures.append("\(name): \(error)")
            print("FAIL: app rsvp \(name): \(error)")
        }
    }

    private static func settle() async {
        for _ in 0..<8 { await Task.yield() }
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    /// Row titles of one menu region: everything after the named header
    /// until the next separator. Section-scoped assertions keep rows with the
    /// same "Title · time" shape in other regions from blurring the check.
    private static func sectionRows(of menu: NSMenu, after header: String) -> [String] {
        guard let headerIndex = menu.items.firstIndex(where: { $0.title == header }) else { return [] }
        return menu.items[(headerIndex + 1)...]
            .prefix { !$0.isSeparatorItem }
            .map(\.title)
    }

    /// Pending-event store recording every RSVP reply.
    private final class Store: EventStoreProtocol {
        var events: [CalendarEvent] = []
        var receivedRSVPs: [(String, String, CalendarEvent.RSVPStatus)] = []
        var respondResult = true
        func requestAccess() async throws -> Bool { true }
        func fetchCalendars() async throws -> [MBCalendar] { [] }
        func fetchEvents(from startDate: Date, to endDate: Date, calendars: [String]) async throws -> [CalendarEvent] { events }
        func respond(toEventID eventID: String, calendarID: String, status: CalendarEvent.RSVPStatus) async -> Bool {
            receivedRSVPs.append((eventID, calendarID, status))
            return respondResult
        }
    }

    /// Status item backing capturing button state.
    private final class Backing: StatusItemBacking {
        let ownedButton = NSButton(frame: NSRect(x: 0, y: 0, width: 32, height: 22))
        var button: NSButton? { ownedButton }
        var menu: NSMenu?
        var length: CGFloat
        init(_ length: CGFloat) { self.length = length }
    }

    private final class Monitor: BadgeMonitoring {
        var onBadgeUpdate: ((String, BadgeValue?) -> Void)?
        func startMonitoring(apps: [MonitoredApp]) {}
        func stopMonitoring() {}
        func updateAppElements(for apps: [MonitoredApp]) {}
        func restartPollTimer() {}
    }

    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private static func invite(_ id: String, in calendar: MBCalendar) -> CalendarEvent {
        invite(id, in: calendar, startingIn: 600)
    }

    /// Offsets pick the invite's slot relative to `now`: positive offsets
    /// build upcoming invites, negative offsets already-ended ones. The
    /// pending filter drops ended invites (endDate > now), so only
    /// upcoming ones drive the badge.
    private static func invite(_ id: String, in calendar: MBCalendar, startingIn offset: TimeInterval) -> CalendarEvent {
        CalendarEvent(
            id: id, title: "Invite \(id)",
            startDate: now.addingTimeInterval(offset), endDate: now.addingTimeInterval(offset + 600),
            location: "Fixture room", notes: nil, url: nil, calendar: calendar,
            organizer: "Owner", attendees: ["Owner", "Me"], myRSVPStatus: .pending
        )
    }

    /// Status bar: "N?" suffix while a meeting is shown, calendar badge
    /// icon while idle, and the answer-invites effect delegation.
    private static func statusBadge(_ c: CoverageContext) async throws {
        let defaults = try c.defaults("rsvp-status")
        defaults.set(true, forKey: Constants.Defaults.featureCalendar)
        defaults.set(true, forKey: Constants.Defaults.featureBadges)
        defaults.set(false, forKey: Constants.Defaults.featureNoSleep)
        defaults.set(0, forKey: Constants.Defaults.meetingTitleMaxLength)
        defaults.set(0, forKey: Constants.Defaults.timeRoundingThreshold)
        defaults.set("relative", forKey: Constants.Defaults.timeFormat)
        let calendar = MBCalendar(id: "rsvp-cal", title: "RSVP", color: "#112233", source: "Fixture")
        defaults.set(try JSONEncoder().encode([calendar.id]), forKey: Constants.Defaults.selectedCalendars)
        let notifications = NotificationCenter()
        let store = Store()
        // Ended invites no longer count as pending, so the badge needs
        // upcoming ones; their meeting rows must be dismissed below to
        // reach the idle-with-invites state.
        store.events = [invite("badge-one", in: calendar, startingIn: 1200), invite("badge-two", in: calendar, startingIn: 1800)]
        let meetings = MeetingManager(eventStore: store, nowProvider: { now }, defaults: defaults, notificationCenter: notifications)
        let unscheduled: (TimeInterval, @escaping () -> Void) -> Timer = { interval, action in
            Timer(timeInterval: interval, repeats: true) { _ in action() }
        }
        let badges = BadgeManager(defaults: defaults, notifications: notifications, trust: { false }, monitor: Monitor(), schedule: unscheduled, requestPermission: {}, openSettings: { _ in })
        let noSleep = NoSleepManager(defaults: defaults, notifications: notifications, workspace: NotificationCenter(), trust: { false }, now: { now }, schedule: unscheduled, activateSleep: { _ in }, deactivateSleep: {}, startActivity: {}, stopActivity: {})
        var items: [Backing] = []
        var answeredInvites: [CalendarEvent.RSVPStatus] = []
        var effects = StatusBarController.Effects()
        effects.makeStatusItem = { length in let backing = Backing(length); items.append(backing); return backing }
        effects.scheduleTimer = { interval, _ in Timer(timeInterval: interval, repeats: false) { _ in } }
        effects.now = { now }
        effects.answerInvite = { _, status in answeredInvites.append(status) }
        // The controller must stay alive: its Combine cancellables die with
        // deallocation and the button would freeze at the init-time layout.
        let controller = StatusBarController(meetingManager: meetings, badgeManager: badges, noSleepManager: noSleep, defaults: defaults, notifications: notifications, effects: effects, onShowPreferences: {})
        await settle()
        await meetings.refreshEvents()
        await settle()
        let button = items[0].ownedButton

        // Upcoming invites are live meetings, so the bar shows the
        // next-event text, not the badge.
        try c.expect(button.imagePosition == .noImage, "Upcoming pending invites surface as the next meeting")

        // Dismissing their rows leaves the invites pending: the idle
        // badge takes over.
        meetings.dismissEvent("badge-one")
        meetings.dismissEvent("badge-two")
        await settle()
        try c.expect(button.imagePosition == .imageOnly, "Dismissed rows with pending invites show the icon layout")
        try c.expect(button.image?.tiffRepresentation != nil, "Pending icon renders")

        // Ended pending invite stays out of the count while an upcoming one stays in.
        store.events = [invite("past", in: calendar, startingIn: -1200), invite("soon", in: calendar, startingIn: 1200)]
        await meetings.refreshEvents()
        await settle()
        let titleWithEnded = button.attributedTitle.string
        try c.expect(titleWithEnded.contains("1?") && !titleWithEnded.contains("2?"), "Ended pending invite does not add to the pending count")

        // Current meeting plus invites: text plus "2?" suffix.
        let current = CalendarEvent(
            id: "current", title: "Current meeting",
            startDate: now.addingTimeInterval(-300), endDate: now.addingTimeInterval(900),
            location: nil, notes: nil, url: nil, calendar: calendar,
            organizer: nil, attendees: [], myRSVPStatus: .accepted
        )
        store.events = [current, invite("one", in: calendar), invite("two", in: calendar)]
        await meetings.refreshEvents()
        await settle()
        try c.expect(button.imagePosition == .noImage, "Meeting shown removes the icon")
        let title = button.attributedTitle.string
        try c.expect(title.contains("2?"), "Meeting title carries the pending count suffix")

        // One invite answered: suffix shrinks to "1?".
        store.events = [current, invite("two", in: calendar)]
        await meetings.refreshEvents()
        await settle()
        try c.expect(button.attributedTitle.string.contains("1?"), "Answered invite drops the suffix count")

        // Answered: suffix disappears once nothing is pending.
        store.events = [current]
        await meetings.refreshEvents()
        await settle()
        try c.expect(!button.attributedTitle.string.contains("?"), "No pending invites means no suffix")

        // Menu rows still route through the effects closure: the payload
        // dispatch lives on MenuActionHandler, so fire the selector the same
        // way AppKit does on a click.
        store.events = [current, invite("one", in: calendar), invite("two", in: calendar)]
        await meetings.refreshEvents()
        await settle()
        if let menu = controller.mainMenuForCoverage {
            let inviteRows = menu.items.filter { row in
                row.submenu != nil && row.title.hasPrefix("Invite ")
            }
            try c.expect(inviteRows.count == 2, "Pending invitations rows appear in the menu")
            for row in inviteRows {
                guard let submenu = row.submenu,
                      let yes = submenu.item(withTitle: "Yes"),
                      let maybe = submenu.item(withTitle: "Maybe"),
                      let no = submenu.item(withTitle: "No") else {
                    throw CoverageContext.Failure(description: "Invite row missing its answer submenu")
                }
                try c.expect(submenu.item(withTitle: "Open in Calendar") != nil, "Invite submenu offers the calendar fallback")
                maybe.target?.perform(maybe.action!, with: maybe)
                no.target?.perform(no.action!, with: no)
                yes.target?.perform(yes.action!, with: yes)
            }
            try c.expect(answeredInvites == [.tentative, .declined, .accepted, .tentative, .declined, .accepted], "Invite submenu answers route to the effect")
        } else {
            try c.expect(false, "Main menu should exist for coverage")
        }
    }

    /// Status bar for time changes: "N!" suffix while a meeting is shown,
    /// orange calendar badge while idle, and the Changed times menu rows
    /// route through the shared join/dismiss actions. The manager only flags
    /// a change between two fetches, so each store mutation below is
    /// followed by a refresh to build the before/after pair.
    private static func timeChangeBadge(_ c: CoverageContext) async throws {
        let defaults = try c.defaults("rsvp-time-badge")
        defaults.set(true, forKey: Constants.Defaults.featureCalendar)
        defaults.set(true, forKey: Constants.Defaults.featureBadges)
        defaults.set(false, forKey: Constants.Defaults.featureNoSleep)
        defaults.set(0, forKey: Constants.Defaults.meetingTitleMaxLength)
        defaults.set(0, forKey: Constants.Defaults.timeRoundingThreshold)
        defaults.set("relative", forKey: Constants.Defaults.timeFormat)
        let calendar = MBCalendar(id: "time-cal", title: "Times", color: "#112233", source: "Fixture")
        defaults.set(try JSONEncoder().encode([calendar.id]), forKey: Constants.Defaults.selectedCalendars)
        let notifications = NotificationCenter()
        let store = Store()
        let moving = CalendarEvent(
            id: "moving", title: "Moved meeting",
            startDate: now.addingTimeInterval(3600), endDate: now.addingTimeInterval(4200),
            location: nil, notes: nil, url: URL(string: "https://zoom.us/j/123456789"), calendar: calendar,
            organizer: nil, attendees: [], myRSVPStatus: .accepted,
            creationDate: now.addingTimeInterval(-600)
        )
        store.events = [moving]
        let meetings = MeetingManager(eventStore: store, nowProvider: { now }, defaults: defaults, notificationCenter: notifications)
        let unscheduled: (TimeInterval, @escaping () -> Void) -> Timer = { interval, action in
            Timer(timeInterval: interval, repeats: false) { _ in action() }
        }
        let badges = BadgeManager(defaults: defaults, notifications: notifications, trust: { false }, monitor: Monitor(), schedule: unscheduled, requestPermission: {}, openSettings: { _ in })
        let noSleep = NoSleepManager(defaults: defaults, notifications: notifications, workspace: NotificationCenter(), trust: { false }, now: { now }, schedule: unscheduled, activateSleep: { _ in }, deactivateSleep: {}, startActivity: {}, stopActivity: {})
        var items: [Backing] = []
        var effects = StatusBarController.Effects()
        effects.makeStatusItem = { length in let backing = Backing(length); items.append(backing); return backing }
        effects.scheduleTimer = { interval, _ in Timer(timeInterval: interval, repeats: false) { _ in } }
        effects.now = { now }
        let controller = StatusBarController(meetingManager: meetings, badgeManager: badges, noSleepManager: noSleep, defaults: defaults, notifications: notifications, effects: effects, onShowPreferences: {})
        await settle()
        await meetings.refreshEvents()
        await settle()
        let button = items[0].ownedButton

        // Baseline fetch: the event is first-seen, nothing changed yet.
        try c.expect(button.attributedTitle.string.contains("!") == false, "No change yet means no bang suffix")

        // While the event sits in Recently added its moves are suppressed,
        // so clear the region before moving it: the bang then flags.
        meetings.markAllRecentAsRead()

        // Window moves: the live meeting text carries the orange "1!".
        let shifted = CalendarEvent(
            id: moving.id, title: moving.title,
            startDate: now.addingTimeInterval(5400), endDate: now.addingTimeInterval(6000),
            location: moving.location, notes: moving.notes, url: moving.meetingLink, calendar: calendar,
            organizer: moving.organizer, attendees: moving.attendees, myRSVPStatus: .accepted,
            creationDate: moving.creationDate
        )
        store.events = [shifted]
        await meetings.refreshEvents()
        await settle()
        try c.expect(button.imagePosition == .noImage, "Moved meeting still shows as text")
        try c.expect(button.attributedTitle.string.contains("1!"), "Moved event adds the bang suffix")

        // Two changed events while a meeting shows: "2!" suffix.
        let second = CalendarEvent(
            id: "second", title: "Second meeting",
            startDate: now.addingTimeInterval(7200), endDate: now.addingTimeInterval(7800),
            location: nil, notes: nil, url: nil, calendar: calendar,
            organizer: nil, attendees: [], myRSVPStatus: .accepted,
            creationDate: now.addingTimeInterval(-300)
        )
        store.events = [shifted, second]
        await meetings.refreshEvents()
        await settle()
        try c.expect(!button.attributedTitle.string.contains("2!"), "First-seen second event is not counted as changed")

        // The second event is still in Recently added, where moves are
        // suppressed; clear the region so both moves below flag.
        meetings.markAllRecentAsRead()

        // Both move in the same fetch: "2!" suffix appears.
        let secondShifted = CalendarEvent(
            id: second.id, title: second.title,
            startDate: now.addingTimeInterval(9000), endDate: now.addingTimeInterval(9600),
            location: second.location, notes: second.notes, url: second.meetingLink, calendar: calendar,
            organizer: second.organizer, attendees: second.attendees, myRSVPStatus: .accepted,
            creationDate: second.creationDate
        )
        let reshifted = CalendarEvent(
            id: shifted.id, title: shifted.title,
            startDate: now.addingTimeInterval(6600), endDate: now.addingTimeInterval(7200),
            location: shifted.location, notes: shifted.notes, url: shifted.meetingLink, calendar: calendar,
            organizer: shifted.organizer, attendees: shifted.attendees, myRSVPStatus: .accepted,
            creationDate: shifted.creationDate
        )
        store.events = [reshifted, secondShifted]
        await meetings.refreshEvents()
        await settle()
        try c.expect(button.attributedTitle.string.contains("2!"), "Two moved events carry the combined suffix")

        // Idle badge: the changed meetings leave the agenda window entirely.
        // The moved meeting drifts into the past (a moved meeting that
        // already ended asks nothing of the user, so it never flags), and the
        // second stays inside the fetch horizon but beyond the agenda cut,
        // where a fresh shift keeps the changed count above zero without a
        // next meeting. The status item falls back to the icon layout.
        let pastMoving = CalendarEvent(
            id: shifted.id, title: shifted.title,
            startDate: now.addingTimeInterval(-7200), endDate: now.addingTimeInterval(-6600),
            location: shifted.location, notes: shifted.notes, url: shifted.meetingLink, calendar: calendar,
            organizer: shifted.organizer, attendees: shifted.attendees, myRSVPStatus: .accepted
        )
        let farSecond = CalendarEvent(
            id: second.id, title: second.title,
            startDate: now.addingTimeInterval(4 * 86400), endDate: now.addingTimeInterval(4 * 86400 + 3600),
            location: second.location, notes: second.notes, url: second.meetingLink, calendar: calendar,
            organizer: second.organizer, attendees: second.attendees, myRSVPStatus: .accepted
        )
        store.events = [pastMoving, farSecond]
        await meetings.refreshEvents()
        await settle()
        try c.expect(button.imagePosition == .imageOnly, "Idle with changes shows the icon layout")
        try c.expect(button.image?.tiffRepresentation != nil, "Changed-times icon renders")
        // Missing-symbol fallback: SF Symbols ship with the OS so the
        // production name always resolves; the coverage hook drives the
        // branch with a nonexistent name and must fall back to the app icon.
        let fallbackIcon = controller.timeChangedIconFallbackForCoverage()
        try c.expect(fallbackIcon === controller.cachedAppIconForCoverage, "Missing symbol falls back to the branded icon")
        // The past move itself never flags: its row stays out of the menu
        // while the far-horizon shift keeps its row in.
        if items[0].menu == nil { items[0].menu = NSMenu() }
        guard let menu = items[0].menu else { throw CoverageContext.Failure(description: "Status backing has no menu") }
        controller.menuWillOpen(menu)
        let changedRows = Self.sectionRows(of: menu, after: "Changed times")
        try c.expect(menu.item(withTitle: "Changed times") != nil, "Changed times header appears in the menu")
        try c.expect(changedRows.contains { $0.hasPrefix("Second meeting ·") }, "Changed rows list the far shifted event")
        try c.expect(!changedRows.contains { $0.hasPrefix("Moved meeting ·") }, "Past-ended move stays out of the changed section")

        // A stable repeat of the same far window clears the changed count,
        // and the status item keeps the icon layout with nothing left to say.
        store.events = [pastMoving, farSecond]
        await meetings.refreshEvents()
        await settle()
        try c.expect(button.imagePosition == .imageOnly, "Idle without changes keeps the icon layout")
        controller.menuWillOpen(menu)
        try c.expect(menu.item(withTitle: "Changed times") == nil, "Stable far window drops the changed section")
    }

    /// Inline invite answers: the responder sends the reply through the
    /// backend, and a rejected answer falls back to the event's own calendar
    /// (Google event page or macOS Calendar) with a toast, never a silent
    /// drop. The Google link is the URL-safe base64 pair Google itself uses.
    private static func inviteAnswers(_ c: CoverageContext) async throws {
        let calendar = MBCalendar(id: "rsvp-cal", title: "RSVP", color: "#112233", source: "Fixture")
        let googleCalendar = MBCalendar(id: "team@example.invalid", title: "Team", color: "#112233", source: "Google")
        let first = invite("first", in: calendar)
        let googleInvite = invite("google-evt", in: googleCalendar)
        var responses: [(String, CalendarEvent.RSVPStatus)] = []
        var respondResult = true
        var openCalls: [String] = []
        var toasts = 0
        let responder = InviteResponder(effects: .init(
            respond: { event, status in
                responses.append((event.id, status))
                return respondResult
            },
            openInCalendar: { event in openCalls.append(event.id) },
            failureMessage: { toasts += 1 }
        ))

        // Accepted answer goes only to the backend: no calendar opens.
        responder.answer(first, .accepted)
        await settle()
        try c.equal(responses.map(\.0), ["first"], "Answer routes to the backend")
        try c.equal(responses.map(\.1), [.accepted], "Answer carries the chosen status")
        try c.expect(openCalls.isEmpty && toasts == 0, "Accepted answer opens nothing")

        // Every answerable status reaches the backend unchanged.
        responder.answer(first, .tentative)
        responder.answer(first, .declined)
        await settle()
        try c.equal(responses.map(\.1), [.accepted, .tentative, .declined], "Maybe and No map to their statuses")

        // Backend rejects: toast surfaces the failure and the calendar opens.
        respondResult = false
        responder.answer(googleInvite, .accepted)
        await settle()
        try c.equal(toasts, 1, "Failed answer surfaces a message")
        try c.equal(openCalls, ["google-evt"], "Failed answer opens the invite's calendar")

        // Calendar fallback: Google provider opens the event page, EventKit
        // opens the app. The provider comes from preferences, so an EventKit
        // calendar named Google still opens the app.
        var openedURLs: [URL] = []
        var openedApps = 0
        let googleEffects = InviteCalendarOpener.Effects(
            provider: { CalendarProvider.google.rawValue },
            openURL: { openedURLs.append($0) },
            openCalendarApp: { openedApps += 1 }
        )
        InviteCalendarOpener.open(googleInvite, effects: googleEffects)
        try c.equal(openedURLs.count, 1, "Google provider opens the event page")
        try c.equal(openedApps, 0, "Google provider leaves the Calendar app closed")
        let expectedEID = Data("google-evt team@example.invalid".utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        try c.expect(openedURLs.first?.absoluteString == "https://calendar.google.com/calendar/event?eid=\(expectedEID)", "Google link encodes event and calendar ids")
        let eventKitEffects = InviteCalendarOpener.Effects(
            provider: { CalendarProvider.eventKit.rawValue },
            openURL: { openedURLs.append($0) },
            openCalendarApp: { openedApps += 1 }
        )
        InviteCalendarOpener.open(googleInvite, effects: eventKitEffects)
        try c.equal(openedURLs.count, 1, "EventKit provider never opens a web page")
        try c.equal(openedApps, 1, "EventKit provider opens macOS Calendar")
        try c.expect(InviteCalendarLink.googleEventURL(eventID: "", calendarID: "cal") == nil, "Empty event id has no link")
        try c.expect(InviteCalendarLink.googleEventURL(eventID: "evt", calendarID: "") == nil, "Empty calendar id has no link")
    }
}
