import AppKit
import BusinessBarCore
import Foundation
@testable import BusinessBar

/// Locks what a test run promises the person at the keyboard: nothing on
/// screen, no synthetic input into their apps. Runs last, so it sees leftovers.
@MainActor
enum AppFocusIsolationScenarios {
    static func run(_ context: CoverageContext) async throws {
        try context.expect(TestRuntime.isCoverageScenarioRun, "The scenario harness declares itself")
        try context.expect(!TestRuntime.allowsSyntheticInput, "Synthetic key events are disabled")
        try context.expect(!TestRuntime.allowsForeignAppAccess, "The real frontmost app is never read")

        // Fixture panels are visible by design (AppKit reads AX only for
        // visible windows), so the check is "on a screen", not "visible".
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

        try context.expect(NSApp.activationPolicy() == .prohibited, "The harness is a prohibited process")

        // With every seam cleared the clipboard path must still not run.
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
