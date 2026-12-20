import AppKit
import Foundation

/// True while the coverage scenario runner drives this process. It runs with
/// a `.prohibited` activation policy, so windows may never become key or
/// they would surface in the user's Space.
enum TestRuntime {
    static var isCoverageScenarioRun: Bool {
        ProcessInfo.processInfo.environment["BUSINESSBAR_COVERAGE_HOME"] != nil
    }

    /// Synthetic key events are posted at the annotated session tap, which
    /// delivers them to whatever the user has focused, not to this process.
    /// A test run must never do that: the scenario harness stays
    /// `.prohibited`, so the events would land in the user's frontmost app.
    /// Poster bodies keep their return contract under test, minus the post.
    static var allowsSyntheticInput: Bool {
        !isCoverageScenarioRun
    }

    /// Same reasoning for the real frontmost-app lookup: inside a scenario
    /// run it can only name some other application, which several production
    /// paths then modify (AX wake, Edit > Copy press). Scenarios that need a
    /// frontmost app inject one.
    static var allowsForeignAppAccess: Bool {
        !isCoverageScenarioRun
    }

    /// Window ordering that never activates: front on the active Space,
    /// never key. Safe for `.prohibited` test processes.
    static func orderFrontWithoutActivating(_ window: NSWindow?) {
        window?.orderFrontRegardless()
    }
}
