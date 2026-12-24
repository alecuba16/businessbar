import XCTest
@testable import BusinessBarCore

final class InviteCalendarLinkTests: XCTestCase {

    func test_googleEventURL_encodesEventAndCalendar() {
        let url = InviteCalendarLink.googleEventURL(eventID: "evt", calendarID: "team@example.com")
        let eid = url?.query?.split(separator: "=").last.map(String.init)
        let decoded = eid.flatMap { Data(base64Encoded: padded($0)) }.map { String(decoding: $0, as: UTF8.self) }
        XCTAssertEqual(decoded, "evt team@example.com")
        XCTAssertEqual(url?.host, "calendar.google.com")
    }

    func test_googleEventURL_isURLSafe() {
        // Characters that produce +, / and = in plain base64.
        let url = InviteCalendarLink.googleEventURL(eventID: "a>b?c~d", calendarID: "z@y.com")
        let eid = url?.query?.replacingOccurrences(of: "eid=", with: "") ?? ""
        XCTAssertFalse(eid.contains("+"))
        XCTAssertFalse(eid.contains("/"))
        XCTAssertFalse(eid.contains("="))
    }

    func test_googleEventURL_rejectsEmptyInput() {
        XCTAssertNil(InviteCalendarLink.googleEventURL(eventID: "", calendarID: "cal"))
        XCTAssertNil(InviteCalendarLink.googleEventURL(eventID: "evt", calendarID: ""))
    }

    private func padded(_ value: String) -> String {
        let remainder = value.count % 4
        guard remainder > 0 else { return value }
        return value + String(repeating: "=", count: 4 - remainder)
    }
}
