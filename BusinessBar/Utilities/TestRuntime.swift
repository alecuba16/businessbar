import AppKit
import Foundation

/// True while the coverage scenario runner drives this process. It runs with
/// a `.prohibited` activation policy, so windows may never become key or
/// they would surface in the user's Space.
enum TestRuntime {
    static var isCoverageScenarioRun: Bool {
        ProcessInfo.processInfo.environment["BUSINESSBAR_COVERAGE_HOME"] != nil
    }

    /// Keystrokes post at the session tap, landing in the user's app, never in
    /// this one. Poster bodies keep their return contract, minus the post.
    static var allowsSyntheticInput: Bool {
        !isCoverageScenarioRun
    }

    /// Inside a test run the frontmost lookup only ever names some other app,
    /// which production paths then modify (AX wake, Edit > Copy press).
    static var allowsForeignAppAccess: Bool {
        !isCoverageScenarioRun
    }

    /// Window ordering that never activates: front on the active Space,
    /// never key. Safe for `.prohibited` test processes.
    static func orderFrontWithoutActivating(_ window: NSWindow?) {
        window?.orderFrontRegardless()
    }
}
