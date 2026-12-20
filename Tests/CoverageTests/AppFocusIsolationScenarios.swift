import AppKit
import BusinessBarCore
import Foundation
@testable import BusinessBar

/// Locks the two promises a test run makes to the person at the keyboard:
/// nothing appears on screen, and no synthetic input reaches their apps.
/// Registered last, so it also inspects what earlier scenarios left behind.
@MainActor
enum AppFocusIsolationScenarios {
    static func run(_ context: CoverageContext) async throws {
        // --- Synthetic input stays off for the whole run.
        try context.expect(TestRuntime.isCoverageScenarioRun, "The scenario harness declares itself")
        try context.expect(!TestRuntime.allowsSyntheticInput, "Synthetic key events are disabled")
        try context.expect(!TestRuntime.allowsForeignAppAccess, "The real frontmost app is never read")

        // --- No window reaches the user's display. Fixture panels are built
        // visible on purpose (AppKit reads AX only for visible windows), then
        // parked far offscreen or made transparent, so the check is "on a
        // screen", not "visible".
        let offenders = NSApp.windows.filter { window in
            guard window.isVisible, window.alphaValue > 0, !window.isMiniaturized else { return false }
            return NSScreen.screens.contains { screen in
                screen.visibleFrame.intersects(window.frame)
            }
        }
        try context.expect(
            offenders.isEmpty,
            "No scenario window intersects a screen: "
                + offenders.map { "\(type(of: $0)) at \(NSStringFromRect($0.frame))" }.joined(separator: ", ")
        )

        // The harness never holds keyboard focus, so AppKit cannot hand it a
        // key window; assert the policy that guarantees it instead.
        try context.expect(NSApp.activationPolicy() == .prohibited, "The harness is a prohibited process")

        // --- Clearing every seam still cannot copy from the user's app. The
        // guard answers nil for the real frontmost lookup, so the clipboard
        // path returns before snapshotting the pasteboard and before any
        // keystroke post, leaving the fixture pasteboard untouched.
        let service = SelectionService()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("untouched", forType: .string)
        let changeCount = board.changeCount
        service.pasteboardOverride = board
        service.focusedElementOverride = { nil }
        service.frontmostApplicationOverride = nil
        service.copyPosterOverride = nil
        service.menuCopyTriggerOverride = nil
        let captured = await service.captureSelectedText()
        try context.expect(
            { if case .failure = captured { return true }; return false }(),
            "Capture without a frontmost app fails instead of copying from the user's app"
        )
        try context.equal(board.changeCount, changeCount, "No copy reaches the pasteboard")
        try context.equal(
            board.string(forType: .string), "untouched", "The pasteboard content is left alone"
        )
    }
}
