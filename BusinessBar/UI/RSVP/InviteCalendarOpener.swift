import AppKit
import BusinessBarCore

/// Opens an invitation in the calendar that owns it: a Google event page
/// for the Google provider, macOS Calendar otherwise, which has no per-event
/// URL. Provider comes from preferences, not the calendar source name.
@MainActor
enum InviteCalendarOpener {
    struct Effects {
        var provider: () -> String = {
            UserDefaults.standard.string(forKey: Constants.Defaults.calendarProvider)
                ?? CalendarProvider.eventKit.rawValue
        }
        var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
        var openCalendarApp: () -> Void = {
            guard RuntimeBundle.isPresent else { return }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            let calendarURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.calendar")
                ?? URL(fileURLWithPath: "/System/Applications/Calendar.app")
            NSWorkspace.shared.openApplication(at: calendarURL, configuration: configuration)
        }

        static var live: Effects { Effects() }
    }

    static func open(_ event: CalendarEvent, effects: Effects = .live) {
        if effects.provider() == CalendarProvider.google.rawValue,
           let url = InviteCalendarLink.googleEventURL(eventID: event.id, calendarID: event.calendar.id) {
            effects.openURL(url)
            return
        }
        effects.openCalendarApp()
    }
}

/// Sends an invitation answer through the active backend. A rejected answer
/// opens the event in its own calendar, never silently dropped.
@MainActor
final class InviteResponder {
    struct Effects {
        var respond: @MainActor (CalendarEvent, CalendarEvent.RSVPStatus) async -> Bool
        var openInCalendar: @MainActor (CalendarEvent) -> Void
        var failureMessage: @MainActor () -> Void

        static var live: Effects {
            Effects(
                respond: { event, status in
                    guard let manager = AppDelegate.sharedMeetingManager() else { return false }
                    return await manager.respond(to: event, status: status)
                },
                openInCalendar: { InviteCalendarOpener.open($0) },
                failureMessage: {
                    ToastCenter.shared.show("Could not send the answer. Opening it in your calendar.", icon: "calendar", duration: 3)
                }
            )
        }
    }

    private let effects: Effects

    init(effects: Effects) {
        self.effects = effects
    }

    func answer(_ event: CalendarEvent, _ status: CalendarEvent.RSVPStatus) {
        Task { @MainActor in
            let ok = await effects.respond(event, status)
            guard !ok else { return }
            effects.failureMessage()
            effects.openInCalendar(event)
        }
    }

    static let shared = InviteResponder(effects: .live)
}
