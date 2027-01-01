import XCTest
@testable import BusinessBarCore

final class LidSleepSuppressorTests: XCTestCase {

    // MARK: - Rule body

    func test_ruleBodyGrantsOnlyTheTwoPMsetCommands() {
        let body = LidSleepSuppressor.ruleBody(user: "someone")
        XCTAssertTrue(body.contains("Cmnd_Alias BUSINESSBAR_LID_SLEEP = /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1"))
        XCTAssertTrue(body.contains("someone ALL=(root) NOPASSWD: BUSINESSBAR_LID_SLEEP"))
        // No blanket grant hidden anywhere in the drop-in.
        XCTAssertFalse(body.contains("NOPASSWD: ALL"))
        XCTAssertFalse(body.contains("NOPASSWD:ALL"))
    }

    func test_ruleBodyRecognisedForSameUser() {
        let body = LidSleepSuppressor.ruleBody(user: "someone")
        XCTAssertTrue(LidSleepSuppressor.ruleBodyGrantsLidSleep(body, user: "someone"))
    }

    func test_ruleBodyRejectedForAnotherUser() {
        let body = LidSleepSuppressor.ruleBody(user: "someone")
        XCTAssertFalse(LidSleepSuppressor.ruleBodyGrantsLidSleep(body, user: "other"))
    }

    func test_ruleBodyRejectedWhenCommandListWidened() {
        let widened = LidSleepSuppressor.ruleBody(user: "someone")
            .replacingOccurrences(of: "disablesleep 1", with: "disablesleep 1, /usr/bin/pmset -a sleep 0")
        XCTAssertFalse(LidSleepSuppressor.ruleBodyGrantsLidSleep(widened, user: "someone"))
    }

    func test_ruleBodyRejectedWhenSecondGrantAdded() {
        let extra = LidSleepSuppressor.ruleBody(user: "someone")
            + "\nother ALL=(root) NOPASSWD: BUSINESSBAR_LID_SLEEP"
        XCTAssertFalse(LidSleepSuppressor.ruleBodyGrantsLidSleep(extra, user: "someone"))
    }

    func test_ruleBodyRejectedWhenBlanketGrantAdded() {
        let extra = LidSleepSuppressor.ruleBody(user: "someone") + "\nsomeone ALL=(root) NOPASSWD: ALL"
        XCTAssertFalse(LidSleepSuppressor.ruleBodyGrantsLidSleep(extra, user: "someone"))
    }

    // MARK: - Install command

    func test_installCommandValidatesBeforeWriting() {
        let command = LidSleepSuppressor.installShellCommand(temporaryPath: "/tmp/staged", rulePath: "/etc/sudoers.d/businessbar-sleep")
        XCTAssertTrue(command.hasPrefix("/usr/sbin/visudo -c -f /tmp/staged &&"))
        XCTAssertTrue(command.contains("/usr/bin/install -m 440 -o root -g wheel /tmp/staged /etc/sudoers.d/businessbar-sleep"))
    }

    func test_installAppleScriptAsksForAdminPrivileges() {
        let script = LidSleepSuppressor.installAppleScript(shellCommand: "true")
        XCTAssertTrue(script.contains("do shell script"))
        XCTAssertTrue(script.contains("with administrator privileges"))
    }

    // MARK: - Rule presence

    func test_ruleInstalledReadsOwnershipPermissionsAndBody() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("lid-sleep-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let rule = root.appendingPathComponent("businessbar-sleep")
        let uid = Int(getuid())

        // Missing file.
        XCTAssertFalse(LidSleepSuppressor.ruleInstalled(at: rule.path, user: "someone", ownerUID: uid))

        // Right body, right owner, group/world read only.
        try LidSleepSuppressor.ruleBody(user: "someone").write(to: rule, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o440], ofItemAtPath: rule.path)
        XCTAssertTrue(LidSleepSuppressor.ruleInstalled(at: rule.path, user: "someone", ownerUID: uid))

        // Group writable drop-in is refused.
        try FileManager.default.setAttributes([.posixPermissions: 0o460], ofItemAtPath: rule.path)
        XCTAssertFalse(LidSleepSuppressor.ruleInstalled(at: rule.path, user: "someone", ownerUID: uid))

        // World writable drop-in is refused. 0o446 is world-writable while
        // staying readable, so the body check is not what rejects it.
        try FileManager.default.setAttributes([.posixPermissions: 0o446], ofItemAtPath: rule.path)
        XCTAssertFalse(LidSleepSuppressor.ruleInstalled(at: rule.path, user: "someone", ownerUID: uid))

        // Group writable but not world writable is refused too. 0o660 is
        // group-writable while keeping the body intact.
        try FileManager.default.setAttributes([.posixPermissions: 0o660], ofItemAtPath: rule.path)
        XCTAssertFalse(LidSleepSuppressor.ruleInstalled(at: rule.path, user: "someone", ownerUID: uid))

        // Group readable only is accepted: the mask only rejects write bits.
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: rule.path)
        XCTAssertTrue(LidSleepSuppressor.ruleInstalled(at: rule.path, user: "someone", ownerUID: uid))

        // Restore permissions, wrong owner refused.
        try FileManager.default.setAttributes([.posixPermissions: 0o440], ofItemAtPath: rule.path)
        XCTAssertFalse(LidSleepSuppressor.ruleInstalled(at: rule.path, user: "someone", ownerUID: uid + 1))

        // Foreign body refused even with the right ownership.
        try "someone ALL=(root) NOPASSWD: ALL".write(to: rule, atomically: true, encoding: .utf8)
        XCTAssertFalse(LidSleepSuppressor.ruleInstalled(at: rule.path, user: "someone", ownerUID: uid))
    }

    // MARK: - Seam behaviour

    func test_ensureAccessSkipsPromptWhenRulePresent() {
        var prompts = 0
        let suppressor = LidSleepSuppressor(
            ruleCheck: { true }, promptInstall: { prompts += 1; return .installed },
            applyFlag: { _ in true }, readFlag: { false }
        )
        XCTAssertEqual(suppressor.ensureAccess(), .allowed)
        XCTAssertEqual(prompts, 0)
        XCTAssertTrue(suppressor.hasAccess)
    }

    func test_ensureAccessPromptsWhenRuleMissing() {
        var prompts = 0
        let suppressor = LidSleepSuppressor(
            ruleCheck: { false }, promptInstall: { prompts += 1; return .installed },
            applyFlag: { _ in true }, readFlag: { false }
        )
        XCTAssertEqual(suppressor.ensureAccess(), .installed)
        XCTAssertEqual(prompts, 1)
    }

    func test_ensureAccessPropagatesRefusalAndFailure() {
        for outcome in [LidSleepSuppressor.AccessOutcome.refused, .failed] {
            let suppressor = LidSleepSuppressor(
                ruleCheck: { false }, promptInstall: { outcome },
                applyFlag: { _ in true }, readFlag: { false }
            )
            XCTAssertEqual(suppressor.ensureAccess(), outcome)
        }
    }

    func test_setEnabledReportsWhatTheBackendAnswered() {
        var writes: [Bool] = []
        var accepted = true
        let suppressor = LidSleepSuppressor(
            ruleCheck: { true }, promptInstall: { .allowed },
            applyFlag: { writes.append($0); return accepted }, readFlag: { false }
        )
        XCTAssertTrue(suppressor.setEnabled(true))
        XCTAssertFalse(suppressor.setEnabled(false) == false)
        XCTAssertEqual(writes, [true, false])

        accepted = false
        XCTAssertFalse(suppressor.setEnabled(true))
    }

    func test_isFlagSetMirrorsTheKernelRead() {
        var flag = false
        let suppressor = LidSleepSuppressor(
            ruleCheck: { true }, promptInstall: { .allowed },
            applyFlag: { _ in true }, readFlag: { flag }
        )
        XCTAssertFalse(suppressor.isFlagSet)
        flag = true
        XCTAssertTrue(suppressor.isFlagSet)
    }

    // MARK: - pmset invocation

    func test_runPMsetUsesPasswordlessSudoWithExactArguments() throws {
        // A stub sudo that records its arguments and exits 0. Printing the
        // arguments proves the exact command shape the sudoers rule allows.
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("lid-pmset-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appendingPathComponent("args.txt")
        let stub = root.appendingPathComponent("sudo-stub")
        try """
        #!/bin/sh
        printf '%s\\n' "$@" > "\(log.path)"
        exit 0
        """.write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)

        XCTAssertTrue(LidSleepSuppressor.runPMset(enabled: true, sudoPath: stub.path, pmsetPath: "/usr/bin/pmset"))
        let onArguments = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(onArguments, ["-n", "/usr/bin/pmset", "-a", "disablesleep", "1"])

        XCTAssertTrue(LidSleepSuppressor.runPMset(enabled: false, sudoPath: stub.path, pmsetPath: "/usr/bin/pmset"))
        let offArguments = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(offArguments, ["-n", "/usr/bin/pmset", "-a", "disablesleep", "0"])
    }

    func test_runPMsetReportsNonZeroExit() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("lid-pmset-fail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let stub = root.appendingPathComponent("sudo-fail")
        try "#!/bin/sh\nexit 1\n".write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        XCTAssertFalse(LidSleepSuppressor.runPMset(enabled: true, sudoPath: stub.path, pmsetPath: "/usr/bin/pmset"))
    }

    func test_runPMsetReportsSpawnFailure() {
        XCTAssertFalse(LidSleepSuppressor.runPMset(enabled: true, sudoPath: "/nonexistent/sudo", pmsetPath: "/usr/bin/pmset"))
    }

    // MARK: - Admin prompt

    func test_promptRuleInstallReportsInstalledOnZeroExit() {
        // A stub osascript that accepts the prompt. Nothing is installed: the
        // prompt wrapper is what this covers, not the shell command it carries.
        let stub = makeStub(name: "osascript-ok", script: "#!/bin/sh\necho \"$@\"\nexit 0\n")
        defer { try? FileManager.default.removeItem(atPath: stub.path) }
        XCTAssertEqual(
            LidSleepSuppressor.promptRuleInstall(user: "someone", rulePath: "/tmp/unused-rule", osascriptPath: stub.path),
            .installed
        )
    }

    func test_promptRuleInstallReportsRefusalFromCancelMessage() {
        let stub = makeStub(name: "osascript-cancel", script: "#!/bin/sh\necho 'execution error: User canceled. (-128)' >&2\nexit 1\n")
        defer { try? FileManager.default.removeItem(atPath: stub.path) }
        XCTAssertEqual(
            LidSleepSuppressor.promptRuleInstall(user: "someone", rulePath: "/tmp/unused-rule", osascriptPath: stub.path),
            .refused
        )
    }

    func test_promptRuleInstallReportsFailureFromOtherError() {
        let stub = makeStub(name: "osascript-fail", script: "#!/bin/sh\necho 'visudo: parse error' >&2\nexit 1\n")
        defer { try? FileManager.default.removeItem(atPath: stub.path) }
        XCTAssertEqual(
            LidSleepSuppressor.promptRuleInstall(user: "someone", rulePath: "/tmp/unused-rule", osascriptPath: stub.path),
            .failed
        )
    }

    func test_promptRuleInstallReportsFailureWhenPromptCannotSpawn() {
        XCTAssertEqual(
            LidSleepSuppressor.promptRuleInstall(user: "someone", rulePath: "/tmp/unused-rule", osascriptPath: "/nonexistent/osascript"),
            .failed
        )
    }

    // MARK: - Helpers

    private func makeStub(name: String, script: String) -> (path: String, directory: URL) {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("lid-\(name)-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent(name)
        try? script.write(to: path, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
        return (path.path, directory)
    }
}
