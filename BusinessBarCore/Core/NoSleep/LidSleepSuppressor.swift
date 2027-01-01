import Foundation
import IOKit
import os.log

/// Lid-closed sleep suppression through the `pmset disablesleep` kernel flag.
///
/// `pmset -a disablesleep 1` writes `SleepDisabled` on IOPMrootDomain, which is
/// the only user-reachable switch that keeps macOS running with the lid shut:
/// power assertions do not cover clamshell sleep. The flag needs root in both
/// directions, so writes go through a sudoers drop-in granting the two exact
/// pmset commands and nothing else.
public final class LidSleepSuppressor {
    public static let rulePath = "/etc/sudoers.d/businessbar-sleep"
    public static let pmsetPath = "/usr/bin/pmset"

    private static let logger = Logger(subsystem: "com.businessbar.app", category: "LidSleep")

    /// Result of making the flag writable.
    public enum AccessOutcome: Equatable {
        /// The sudoers rule was already there.
        case allowed
        /// The admin prompt was approved and the rule written.
        case installed
        /// The user backed out of the admin prompt.
        case refused
        /// The prompt ran but the rule did not land.
        case failed
    }

    private let ruleCheck: () -> Bool
    private let promptInstall: () -> AccessOutcome
    private let applyFlag: (Bool) -> Bool
    private let readFlag: () -> Bool

    public init(ruleCheck: @escaping () -> Bool,
                promptInstall: @escaping () -> AccessOutcome,
                applyFlag: @escaping (Bool) -> Bool,
                readFlag: @escaping () -> Bool) {
        self.ruleCheck = ruleCheck
        self.promptInstall = promptInstall
        self.applyFlag = applyFlag
        self.readFlag = readFlag
    }

    public static let live = LidSleepSuppressor(
        ruleCheck: { LidSleepSuppressor.ruleInstalled() },
        promptInstall: { LidSleepSuppressor.promptRuleInstall(user: NSUserName()) },
        applyFlag: { LidSleepSuppressor.runPMset(enabled: $0) },
        readFlag: { LidSleepSuppressor.readKernelFlag() }
    )

    // MARK: - Seam

    public var hasAccess: Bool { ruleCheck() }

    /// Checks the drop-in, asking for the admin password only when missing.
    public func ensureAccess() -> AccessOutcome {
        ruleCheck() ? .allowed : promptInstall()
    }

    /// Writes the kernel flag. False means the write did not land.
    @discardableResult
    public func setEnabled(_ enabled: Bool) -> Bool {
        let applied = applyFlag(enabled)
        if applied {
            Self.logger.info("SleepDisabled write accepted: \(enabled ? "on" : "off")")
        } else {
            Self.logger.error("SleepDisabled write rejected: \(enabled ? "on" : "off")")
        }
        return applied
    }

    /// Kernel's current answer, read without privilege.
    public var isFlagSet: Bool { readFlag() }

    // MARK: - Sudoers rule

    /// Drop-in body. The alias limits passwordless root to the two exact
    /// `pmset -a disablesleep` commands.
    public static func ruleBody(user: String) -> String {
        """
        # Installed by BusinessBar for the lid-closed sleep toggle.
        Cmnd_Alias BUSINESSBAR_LID_SLEEP = \(pmsetPath) -a disablesleep 0, \(pmsetPath) -a disablesleep 1
        \(user) ALL=(root) NOPASSWD: BUSINESSBAR_LID_SLEEP
        """
    }

    /// The exact alias line the drop-in must carry. Matching the whole line
    /// rather than a substring is what stops a widened command list from
    /// passing: appending another pmset command changes the line.
    public static let aliasLine = "Cmnd_Alias BUSINESSBAR_LID_SLEEP = \(pmsetPath) -a disablesleep 0, \(pmsetPath) -a disablesleep 1"

    /// True when the body carries our alias with the exact two commands and
    /// grants only that alias to the user.
    public static func ruleBodyGrantsLidSleep(_ body: String, user: String) -> Bool {
        let lines = body.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let aliasLines = lines.filter { $0.hasPrefix("Cmnd_Alias BUSINESSBAR_LID_SLEEP") }
        let grantLines = lines.filter { $0.hasPrefix(user + " ") && $0.contains("NOPASSWD:") }
        guard aliasLines == [aliasLine] else { return false }
        guard grantLines == ["\(user) ALL=(root) NOPASSWD: BUSINESSBAR_LID_SLEEP"] else { return false }
        // A second NOPASSWD grant anywhere (another user, another command)
        // would mean the drop-in is wider than what this app installs.
        return lines.filter { $0.contains("NOPASSWD:") }.count == 1
    }

    /// Shell command that validates the staged rule and installs it as root.
    public static func installShellCommand(temporaryPath: String, rulePath: String) -> String {
        "/usr/sbin/visudo -c -f \(temporaryPath) && /usr/bin/install -m 440 -o root -g wheel \(temporaryPath) \(rulePath)"
    }

    /// AppleScript wrapper that raises the admin prompt around the command.
    public static func installAppleScript(shellCommand: String) -> String {
        "do shell script \"\(shellCommand)\" with administrator privileges"
    }

    /// True when the drop-in exists, is owned by root, is not group or world
    /// writable, and carries our two-command grant.
    public static func ruleInstalled(at path: String = rulePath,
                                     user: String = NSUserName(),
                                     ownerUID: Int = 0) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let owner = attributes[.ownerAccountID] as? NSNumber, owner.intValue == ownerUID,
              let permissions = attributes[.posixPermissions] as? NSNumber,
              permissions.intValue & 0o022 == 0,
              let body = try? String(contentsOfFile: path, encoding: .utf8) else {
            return false
        }
        return ruleBodyGrantsLidSleep(body, user: user)
    }

    /// Raises the admin prompt, writes the rule, and reports how it went.
    public static func promptRuleInstall(user: String = NSUserName(),
                                         rulePath: String = rulePath,
                                         osascriptPath: String = "/usr/bin/osascript",
                                         temporaryDirectory: String = NSTemporaryDirectory()) -> AccessOutcome {
        let temporaryPath = temporaryDirectory + "businessbar-sleep-\(UUID().uuidString)"
        do {
            try ruleBody(user: user).write(toFile: temporaryPath, atomically: true, encoding: .utf8)
        } catch {
            logger.error("Could not stage sudoers rule: \(error.localizedDescription)")
            return .failed
        }
        defer { try? FileManager.default.removeItem(atPath: temporaryPath) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: osascriptPath)
        process.arguments = [
            "-e",
            installAppleScript(shellCommand: installShellCommand(temporaryPath: temporaryPath, rulePath: rulePath))
        ]
        let stderr = Pipe()
        process.standardError = stderr
        do {
            try process.run()
        } catch {
            logger.error("Could not run the admin prompt: \(error.localizedDescription)")
            return .failed
        }
        process.waitUntilExit()
        if process.terminationStatus == 0 {
            logger.info("Sudoers rule installed")
            return .installed
        }
        // osascript reports the user's Cancel with -128, the shell words the
        // same refusal as "User canceled".
        let message = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        logger.info("Sudoers rule install ended with exit \(process.terminationStatus)")
        return message.contains("User canceled") || message.contains("-128") ? .refused : .failed
    }

    // MARK: - pmset

    /// Runs the flag write through `sudo -n`, so a missing rule fails fast
    /// instead of waiting on a password prompt nobody can answer.
    public static func runPMset(enabled: Bool,
                                sudoPath: String = "/usr/bin/sudo",
                                pmsetPath: String = pmsetPath) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: sudoPath)
        process.arguments = ["-n", pmsetPath, "-a", "disablesleep", enabled ? "1" : "0"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            logger.error("Could not run sudo: \(error.localizedDescription)")
            return false
        }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    /// Reads `SleepDisabled` from IOPMrootDomain. Needs no privilege.
    public static func readKernelFlag() -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        guard let value = IORegistryEntryCreateCFProperty(
            service, "SleepDisabled" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() else {
            return false
        }
        return (value as? NSNumber)?.boolValue ?? false
    }
}
