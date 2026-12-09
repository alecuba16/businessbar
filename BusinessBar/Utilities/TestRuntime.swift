import AppKit
import Foundation

/// True while the coverage scenario runner drives this process. The runner
/// executes on the user's desktop with a `.prohibited` activation policy,
/// so no window may become key and no app activation may be requested:
/// those calls are ignored anyway, but key windows it creates would still
/// surface in the user's Space. Controllers route `show()` through this
/// flag to keep the suite background-safe.
enum TestRuntime {
    static var isCoverageScenarioRun: Bool {
        ProcessInfo.processInfo.environment["BUSINESSBAR_COVERAGE_HOME"] != nil
    }

    /// Window ordering that never activates: ordered front on the active
    /// Space of a `.prohibited` process without taking key status.
    static func orderFrontWithoutActivating(_ window: NSWindow?) {
        window?.orderFrontRegardless()
    }
}