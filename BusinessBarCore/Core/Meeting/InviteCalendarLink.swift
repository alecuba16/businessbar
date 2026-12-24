import Foundation

/// Web links for invitations that are answered outside the app.
public enum InviteCalendarLink {
    /// Google Calendar event page for one event. Google's `eid` parameter is
    /// the URL-safe base64 of "<eventID> <calendarID>", the shape its own
    /// event links use.
    public static func googleEventURL(eventID: String, calendarID: String) -> URL? {
        guard !eventID.isEmpty, !calendarID.isEmpty else { return nil }
        let encoded = Data("\(eventID) \(calendarID)".utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return URL(string: "https://calendar.google.com/calendar/event?eid=\(encoded)")
    }
}
