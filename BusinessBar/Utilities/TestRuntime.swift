import AppKit
import Foundation

/// True while the coverage scenario runner drives this process. It runs with
/// a `.prohibited` activation policy, so windows may never become key or
/// they would surface in the user's Space.
enum TestRuntime {
    static var isCoverageScenarioRun: Bool {
        ProcessInfo.processInfo.environment["BUSINESSBAR_COVERAGE_HOME"] != nil
    }

    /// Window ordering that never activates: front on the active Space,
    /// never key. Safe for `.prohibited` test processes.
    static func orderFrontWithoutActivating(_ window: NSWindow?) {
        window?.orderFrontRegardless()
    }
}
