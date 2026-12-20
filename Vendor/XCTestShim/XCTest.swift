// Minimal XCTest-compatible module for Command Line Tools builds.
//
// XCTest.framework ships only with full Xcode, so `swift test` cannot even
// compile the unit-test target on a CLT-only machine (see DEVELOPMENT.md).
// This module supplies the API surface that Tests/BusinessBarTests uses, with
// assertions that record failures instead of aborting, so the suite runs as a
// plain executable and reports a truthful pass/fail.
//
// Scope: the assert family, test-case base class, and teardown blocks. Test
// discovery is NOT a module concern: an explicit runner calls each method,
// because XCTest's own discovery lives in the framework being replaced.
@_exported import Foundation

/// Failures recorded during a run. Thread-safe because tests may assert from
/// background tasks and URLProtocol stubs.
public final class XCTestFailureRecorder: @unchecked Sendable {
    public static let shared = XCTestFailureRecorder()
    private let lock = NSLock()
    private var entries: [String] = []
    private var current = ""

    public func setCurrentTest(_ name: String) {
        lock.lock(); current = name; lock.unlock()
    }

    public func record(_ message: String, file: String, line: UInt) {
        lock.lock()
        entries.append("\(current) \(file):\(line): \(message)")
        lock.unlock()
    }

    public var failures: [String] {
        lock.lock(); defer { lock.unlock() }; return entries
    }
}

open class XCTestCase {
    public init() {}

    open func setUp() {}
    open func tearDown() {}

    /// Runs a closure after the test. The shim runs blocks at tearDown time;
    /// callers here use them for cleanup, so ordering after the body is what
    /// matters.
    public func addTeardownBlock(_ block: @escaping () async throws -> Void) {
        pendingTeardowns.append(block)
    }

    public func addTeardownBlock(_ block: @escaping () throws -> Void) {
        pendingTeardowns.append { try block() }
    }

    private lazy var pendingTeardowns: [() async throws -> Void] = []

    /// Called by the runner after the test body to flush teardown blocks.
    public func runPendingTeardowns() async {
        let blocks = pendingTeardowns
        pendingTeardowns.removeAll()
        for block in blocks { try? await block() }
    }
}

private func describe(_ value: Any?) -> String {
    switch value {
    case .none: return "nil"
    case .some(let wrapped): return String(describing: wrapped)
    }
}

private func check(
    _ passed: Bool,
    _ message: @autoclosure () -> String,
    _ file: String,
    _ line: UInt,
    _ label: String
) {
    guard !passed else { return }
    let suffix = message()
    XCTestFailureRecorder.shared.record(
        suffix.isEmpty ? label : "\(label) - \(suffix)",
        file: file,
        line: line
    )
}

public func XCTAssertTrue(_ expression: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    let value = (try? expression()) ?? false
    check(value, message(), "\(file)", line, "XCTAssertTrue failed")
}

public func XCTAssertFalse(_ expression: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    let value = (try? expression()) ?? false
    check(!value, message(), "\(file)", line, "XCTAssertFalse failed")
}

public func XCTAssertNil(_ expression: @autoclosure () throws -> Any?, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    let value = try? expression()
    check(value == nil, message(), "\(file)", line, "XCTAssertNil failed: \(describe(value))")
}

public func XCTAssertNotNil(_ expression: @autoclosure () throws -> Any?, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    let value = try? expression()
    check(value != nil, message(), "\(file)", line, "XCTAssertNotNil failed")
}

public func XCTAssertEqual<T: Equatable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    let (lhs, rhs) = ((try? a()), (try? b()))
    check(lhs == rhs, message(), "\(file)", line, "XCTAssertEqual failed: \(describe(lhs)) != \(describe(rhs))")
}

/// Tolerance overload. Compared within `accuracy`, not for equality: an
/// exact comparison here made every `accuracy:` assertion stricter than the
/// XCTest one it replaces.
public func XCTAssertEqual<T: BinaryFloatingPoint>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, accuracy: T, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    let (lhs, rhs) = ((try? a()), (try? b()))
    let passed = lhs.map { l in rhs.map { r in abs(l - r) <= accuracy } ?? false } ?? false
    check(
        passed, message(), "\(file)", line,
        "XCTAssertEqual failed: \(describe(lhs)) != \(describe(rhs)) +/- \(accuracy)"
    )
}

public func XCTAssertNotEqual<T: Equatable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    let (lhs, rhs) = ((try? a()), (try? b()))
    check(lhs != rhs, message(), "\(file)", line, "XCTAssertNotEqual failed: both \(describe(lhs))")
}

public func XCTAssertGreaterThan<T: Comparable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    let (lhs, rhs) = ((try? a()), (try? b()))
    let passed: Bool
    if let lhs, let rhs { passed = lhs > rhs } else { passed = false }
    check(passed, message(), "\(file)", line, "XCTAssertGreaterThan failed: \(describe(lhs)) <= \(describe(rhs))")
}

public func XCTAssertLessThan<T: Comparable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    let (lhs, rhs) = ((try? a()), (try? b()))
    let passed: Bool
    if let lhs, let rhs { passed = lhs < rhs } else { passed = false }
    check(passed, message(), "\(file)", line, "XCTAssertLessThan failed: \(describe(lhs)) >= \(describe(rhs))")
}

public func XCTFail(_ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    XCTestFailureRecorder.shared.record(message().isEmpty ? "XCTFail" : message(), file: "\(file)", line: line)
}

/// Records a failure that is not an assertion, like a test method that threw.
/// Same target as XCTFail, separated so the runner's generated code reads as
/// what happened rather than as a bare assertion.
public func XCTAssertFailure(_ message: String, file: StaticString = #filePath, line: UInt = #line) {
    XCTestFailureRecorder.shared.record(message, file: "\(file)", line: line)
}

public struct XCTSkip: Error {}

public func XCTSkipIf(_ condition: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) throws {
    if (try? condition()) == true { throw XCTSkip() }
}

public func XCTUnwrap<T>(_ expression: @autoclosure () throws -> T?, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) throws -> T {
    guard let value = try expression() else {
        XCTestFailureRecorder.shared.record(message().isEmpty ? "XCTUnwrap failed: nil" : message(), file: "\(file)", line: line)
        throw XCTSkip()
    }
    return value
}
