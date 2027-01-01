import XCTest
@testable import BusinessBarCore

@MainActor
final class NoSleepManagerTests: XCTestCase {
    private var clock = Date(timeIntervalSince1970: 1_000)
    private lazy var defaults: UserDefaults = {
        let name = "com.businessbar.tests.nosleep.\(UUID().uuidString)"
        let value = UserDefaults(suiteName: name)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        return value
    }()

    /// Records what the manager asked of the kernel. Defaults to a suppressor
    /// with no rule installed, so no test ever runs sudo or pmset for real.
    private struct LidStub {
        var hasAccess = false
        var applyResult = true
        var flagSet = false
        var writes: [Bool] = []
    }
    private var lidStub = LidStub()
    private var thermalNow = ProcessInfo.ThermalState.nominal

    /// The shim runner calls `setUp` once per suite, not per test, so every
    /// lid test starts from `beginLidTest()` and takes its own defaults suite:
    /// the disabled-feature case turns the kill-switch off, which would
    /// otherwise reach the activation tests that run after it.
    private func beginLidTest(ruleInstalled: Bool = true) -> UserDefaults {
        lidStub = LidStub()
        lidStub.hasAccess = ruleInstalled
        thermalNow = .nominal
        let name = "com.businessbar.tests.lid.\(UUID().uuidString)"
        let value = UserDefaults(suiteName: name)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        value.set(true, forKey: Constants.Defaults.featureNoSleep)
        return value
    }

    private func makeSuppressor() -> LidSleepSuppressor {
        LidSleepSuppressor(
            ruleCheck: { [self] in lidStub.hasAccess },
            promptInstall: { .allowed },
            applyFlag: { [self] enabled in
                lidStub.writes.append(enabled)
                return lidStub.applyResult
            },
            readFlag: { [self] in lidStub.flagSet }
        )
    }

    private func makeManager(defaults: UserDefaults? = nil,
                             lidSleep: LidSleepSuppressor? = nil) -> NoSleepManager {
        NoSleepManager(defaults: defaults ?? self.defaults, notifications: NotificationCenter(), workspace: NotificationCenter(),
                       trust: { false }, now: { self.clock },
                       schedule: { interval, _ in Timer(timeInterval: interval, repeats: false) { _ in } },
                       activateSleep: { _ in }, deactivateSleep: {}, startActivity: {}, stopActivity: {},
                       lidSleep: lidSleep ?? makeSuppressor(),
                       thermalState: { [self] in thermalNow })
    }

    // MARK: - Lid-closed keep awake

    func test_lidFlagNotWrittenWhenPreferenceOff() {
        let suite = beginLidTest()
        let manager = makeManager(defaults: suite)
        manager.activate(duration: nil)
        XCTAssertEqual(lidStub.writes, [])
        XCTAssertFalse(suite.bool(forKey: Constants.Defaults.noSleepLidClosedApplied))
    }

    func test_lidFlagWrittenOnActivateWhenPreferenceOn() {
        let suite = beginLidTest()
        suite.set(true, forKey: Constants.Defaults.noSleepLidClosed)
        let manager = makeManager(defaults: suite)
        manager.activate(duration: nil)
        XCTAssertEqual(lidStub.writes, [true])
        XCTAssertTrue(suite.bool(forKey: Constants.Defaults.noSleepLidClosedApplied))
    }

    func test_lidFlagSkippedWhenRuleMissing() {
        let suite = beginLidTest(ruleInstalled: false)
        suite.set(true, forKey: Constants.Defaults.noSleepLidClosed)
        let manager = makeManager(defaults: suite)
        manager.activate(duration: nil)
        XCTAssertEqual(lidStub.writes, [])
        XCTAssertFalse(suite.bool(forKey: Constants.Defaults.noSleepLidClosedApplied))
    }

    func test_lidFlagNotMarkedWhenWriteRejected() {
        let suite = beginLidTest()
        lidStub.applyResult = false
        suite.set(true, forKey: Constants.Defaults.noSleepLidClosed)
        let manager = makeManager(defaults: suite)
        manager.activate(duration: nil)
        XCTAssertEqual(lidStub.writes, [true])
        XCTAssertFalse(suite.bool(forKey: Constants.Defaults.noSleepLidClosedApplied))
    }

    func test_deactivateClearsLidFlagWeSet() {
        let suite = beginLidTest()
        suite.set(true, forKey: Constants.Defaults.noSleepLidClosed)
        let manager = makeManager(defaults: suite)
        manager.activate(duration: nil)
        manager.deactivate()
        XCTAssertEqual(lidStub.writes, [true, false])
        XCTAssertFalse(suite.bool(forKey: Constants.Defaults.noSleepLidClosedApplied))
    }

    func test_deactivateLeavesFlagItDidNotSet() {
        let suite = beginLidTest()
        let manager = makeManager(defaults: suite)
        // No activation, so this app never wrote the flag.
        manager.deactivate()
        XCTAssertEqual(lidStub.writes, [])
    }

    func test_clearingLidFlagOnlyHappensOnce() {
        let suite = beginLidTest()
        suite.set(true, forKey: Constants.Defaults.noSleepLidClosed)
        let manager = makeManager(defaults: suite)
        manager.activate(duration: nil)
        manager.deactivate()
        manager.clearLidClosedFlag()
        XCTAssertEqual(lidStub.writes, [true, false], "the marker is gone, so no second clear runs")
    }

    func test_reconcileClearsFlagLeftByPreviousRun() {
        let suite = beginLidTest()
        suite.set(true, forKey: Constants.Defaults.noSleepLidClosedApplied)
        let manager = makeManager(defaults: suite)
        manager.reconcileLidClosedFlag()
        XCTAssertEqual(lidStub.writes, [false])
        XCTAssertFalse(suite.bool(forKey: Constants.Defaults.noSleepLidClosedApplied))
    }

    func test_reconcileDoesNothingWithoutMarker() {
        let suite = beginLidTest()
        let manager = makeManager(defaults: suite)
        manager.reconcileLidClosedFlag()
        XCTAssertEqual(lidStub.writes, [])
    }

    func test_lidMarkerWrittenBeforeTheKernelWrite() {
        let suite = beginLidTest()
        suite.set(true, forKey: Constants.Defaults.noSleepLidClosed)
        var markerDuringWrite: Bool?
        let suppressor = LidSleepSuppressor(
            ruleCheck: { true },
            promptInstall: { .allowed },
            applyFlag: { _ in
                markerDuringWrite = suite.bool(forKey: Constants.Defaults.noSleepLidClosedApplied)
                return true
            },
            readFlag: { false }
        )
        let manager = makeManager(defaults: suite, lidSleep: suppressor)
        manager.activate(duration: nil)
        XCTAssertEqual(markerDuringWrite, true, "a crash mid-write still leaves a marker to reconcile")
    }

    func test_reconcileClearsUnclaimedFlagWhenPreferenceOff() {
        let suite = beginLidTest()
        lidStub.flagSet = true
        let manager = makeManager(defaults: suite)
        manager.reconcileLidClosedFlag()
        XCTAssertEqual(lidStub.writes, [false], "a flag no run owns and the tickbox does not want is released")
        XCTAssertFalse(suite.bool(forKey: Constants.Defaults.noSleepLidClosedApplied))
    }

    func test_reconcileLeavesHandSetFlagWhilePreferenceOn() {
        let suite = beginLidTest()
        lidStub.flagSet = true
        suite.set(true, forKey: Constants.Defaults.noSleepLidClosed)
        let manager = makeManager(defaults: suite)
        manager.reconcileLidClosedFlag()
        XCTAssertEqual(lidStub.writes, [], "a flag set by hand for a wished hold survives launch")
    }

    func test_reconcileLeavesFlagAloneWhileActive() {
        let suite = beginLidTest()
        suite.set(true, forKey: Constants.Defaults.noSleepLidClosed)
        let manager = makeManager(defaults: suite)
        manager.activate(duration: nil)
        manager.reconcileLidClosedFlag()
        XCTAssertEqual(lidStub.writes, [true], "active session keeps its flag")
    }

    func test_applyLidFlagDoesNothingWhenInactive() {
        let suite = beginLidTest()
        suite.set(true, forKey: Constants.Defaults.noSleepLidClosed)
        let manager = makeManager(defaults: suite)
        manager.applyLidClosedFlag()
        XCTAssertEqual(lidStub.writes, [])
    }

    func test_applyLidFlagClearsWhenPreferenceSwitchedOff() {
        let suite = beginLidTest()
        suite.set(true, forKey: Constants.Defaults.noSleepLidClosed)
        let manager = makeManager(defaults: suite)
        manager.activate(duration: nil)
        suite.set(false, forKey: Constants.Defaults.noSleepLidClosed)
        manager.applyLidClosedFlag()
        XCTAssertEqual(lidStub.writes, [true, false])
    }

    func test_applyLidFlagIgnoredWhenFeatureDisabled() {
        let suite = beginLidTest()
        suite.set(false, forKey: Constants.Defaults.featureNoSleep)
        suite.set(true, forKey: Constants.Defaults.noSleepLidClosed)
        let manager = makeManager(defaults: suite)
        manager.activate(duration: nil)
        XCTAssertEqual(lidStub.writes, [])
    }

    // MARK: - Thermal guard

    func test_thermalPressureReleasesLidFlagOnActivate() {
        let suite = beginLidTest()
        suite.set(true, forKey: Constants.Defaults.noSleepLidClosed)
        thermalNow = .serious
        let manager = makeManager(defaults: suite)
        manager.activate(duration: nil)
        XCTAssertEqual(lidStub.writes, [], "serious heat never sets the flag")
        XCTAssertFalse(suite.bool(forKey: Constants.Defaults.noSleepLidClosedApplied))
    }

    func test_fairThermalStateStillHoldsLidClosed() {
        let suite = beginLidTest()
        suite.set(true, forKey: Constants.Defaults.noSleepLidClosed)
        thermalNow = .fair
        let manager = makeManager(defaults: suite)
        manager.activate(duration: nil)
        XCTAssertEqual(lidStub.writes, [true], "fair is not enough to release the hold")
    }

    func test_criticalThermalPressureReleasesLidFlag() {
        let suite = beginLidTest()
        suite.set(true, forKey: Constants.Defaults.noSleepLidClosed)
        thermalNow = .critical
        let manager = makeManager(defaults: suite)
        manager.activate(duration: nil)
        XCTAssertEqual(lidStub.writes, [])
    }

    func test_thermalPressureClearsFlagAlreadySet() {
        let suite = beginLidTest()
        suite.set(true, forKey: Constants.Defaults.noSleepLidClosed)
        let manager = makeManager(defaults: suite)
        manager.activate(duration: nil)
        XCTAssertEqual(lidStub.writes, [true])
        thermalNow = .serious
        manager.applyThermalPolicy()
        XCTAssertEqual(lidStub.writes, [true, false], "heat releases the flag it was holding")
        XCTAssertFalse(suite.bool(forKey: Constants.Defaults.noSleepLidClosedApplied))
    }

    func test_flagComesBackAfterCoolingDown() {
        let suite = beginLidTest()
        suite.set(true, forKey: Constants.Defaults.noSleepLidClosed)
        let manager = makeManager(defaults: suite)
        manager.activate(duration: nil)
        thermalNow = .serious
        manager.applyThermalPolicy()
        thermalNow = .nominal
        manager.applyThermalPolicy()
        XCTAssertEqual(lidStub.writes, [true, false, true], "cooling re-applies the hold")
        XCTAssertTrue(suite.bool(forKey: Constants.Defaults.noSleepLidClosedApplied))
    }

    func test_thermalPressureLiftsSleepAssertionAndRestoresIt() {
        let suite = beginLidTest()
        var activations = 0
        var deactivations = 0
        let manager = NoSleepManager(
            defaults: suite, notifications: NotificationCenter(), workspace: NotificationCenter(),
            trust: { false }, now: { self.clock },
            schedule: { interval, _ in Timer(timeInterval: interval, repeats: false) { _ in } },
            activateSleep: { _ in activations += 1 }, deactivateSleep: { deactivations += 1 },
            startActivity: {}, stopActivity: {},
            lidSleep: makeSuppressor(), thermalState: { [self] in thermalNow }
        )
        manager.activate(duration: nil)
        XCTAssertEqual(activations, 1, "activation creates the idle sleep assertion")
        thermalNow = .serious
        manager.applyThermalPolicy()
        XCTAssertEqual(deactivations, 1, "heat releases the idle sleep assertion")
        thermalNow = .fair
        manager.applyThermalPolicy()
        XCTAssertEqual(activations, 2, "cooling creates the assertion again")
    }

    func test_thermalPolicyIgnoresRepeatedStateWithoutChange() {
        let suite = beginLidTest()
        var deactivations = 0
        let manager = NoSleepManager(
            defaults: suite, notifications: NotificationCenter(), workspace: NotificationCenter(),
            trust: { false }, now: { self.clock },
            schedule: { interval, _ in Timer(timeInterval: interval, repeats: false) { _ in } },
            activateSleep: { _ in }, deactivateSleep: { deactivations += 1 },
            startActivity: {}, stopActivity: {},
            lidSleep: makeSuppressor(), thermalState: { [self] in thermalNow }
        )
        manager.activate(duration: nil)
        thermalNow = .serious
        manager.applyThermalPolicy()
        manager.applyThermalPolicy()
        XCTAssertEqual(deactivations, 1, "a second report of the same state does nothing")
    }

    func test_thermalPolicyDoesNothingWhileInactive() {
        let suite = beginLidTest()
        thermalNow = .serious
        let manager = makeManager(defaults: suite)
        manager.applyThermalPolicy()
        XCTAssertEqual(lidStub.writes, [], "an inactive manager has no blocks to lift")
    }

    func test_tickboxChangeWhileHotDoesNotSetFlag() {
        let suite = beginLidTest()
        suite.set(true, forKey: Constants.Defaults.noSleepLidClosed)
        thermalNow = .serious
        let manager = makeManager(defaults: suite)
        manager.activate(duration: nil)
        manager.applyLidClosedFlag()
        XCTAssertEqual(lidStub.writes, [], "a hot Mac never sets the flag on a preference change")
    }

    // MARK: - Initial State

    func test_initialStateIsInactive() {
        let manager = makeManager()
        XCTAssertFalse(manager.isActive)
        XCTAssertEqual(manager.timeRemaining, 0)
    }

    func test_initialModeIsSystemOnly() {
        let manager = makeManager()
        XCTAssertEqual(manager.mode, .systemOnly)
    }

    // MARK: - Activation

    func test_activateWithDurationSetsActiveAndTimeRemaining() {
        let manager = makeManager()
        manager.activate(duration: 3600)
        XCTAssertTrue(manager.isActive)
        XCTAssertEqual(manager.timeRemaining, 3600, accuracy: 1)
    }

    func test_activateIndefinitelySetsInfiniteTimeRemaining() {
        let manager = makeManager()
        manager.activate(duration: nil)
        XCTAssertTrue(manager.isActive)
        XCTAssertTrue(manager.timeRemaining.isInfinite)
    }

    func test_activateWithMode() {
        let manager = makeManager()
        manager.activate(duration: nil, mode: .systemAndDisplay)
        XCTAssertTrue(manager.isActive)
        XCTAssertEqual(manager.mode, .systemAndDisplay)
    }

    func test_activateWithoutModePreservesCurrentMode() {
        let manager = makeManager()

        // Default mode is systemOnly; activating without an explicit mode keeps it
        manager.activate(duration: nil)
        XCTAssertEqual(manager.mode, .systemOnly)
        manager.deactivate()

        // Set mode to systemAndDisplay, deactivate, then reactivate without mode
        manager.activate(duration: nil, mode: .systemAndDisplay)
        XCTAssertEqual(manager.mode, .systemAndDisplay)
        manager.deactivate()

        // Mode persists across deactivate; activating without mode should keep it
        manager.activate(duration: nil)
        XCTAssertEqual(manager.mode, .systemAndDisplay)
    }

    func test_activateWithDurationNilAndNoModeUsesDefaults() {
        let manager = makeManager()
        manager.activate(duration: nil)
        XCTAssertTrue(manager.isActive)
        XCTAssertTrue(manager.timeRemaining.isInfinite)
        XCTAssertEqual(manager.mode, .systemOnly)
    }

    // MARK: - Deactivation

    func test_deactivateResetsState() {
        let manager = makeManager()
        manager.activate(duration: 60)
        manager.deactivate()
        XCTAssertFalse(manager.isActive)
        XCTAssertEqual(manager.timeRemaining, 0)
    }

    func test_deactivatePreservesMode() {
        let manager = makeManager()
        manager.activate(duration: nil, mode: .systemAndDisplay)
        XCTAssertEqual(manager.mode, .systemAndDisplay)

        manager.deactivate()

        // Mode is NOT reset by deactivate — it persists for the next activation
        XCTAssertEqual(manager.mode, .systemAndDisplay)
    }

    func test_deactivateAfterIndefiniteActivation() {
        let manager = makeManager()
        manager.activate(duration: nil)
        XCTAssertTrue(manager.timeRemaining.isInfinite)

        manager.deactivate()

        XCTAssertFalse(manager.isActive)
        XCTAssertEqual(manager.timeRemaining, 0)
    }

    // MARK: - Toggle

    func test_toggleActivatesWhenInactive() {
        let manager = makeManager()
        XCTAssertFalse(manager.isActive)

        manager.toggle()

        XCTAssertTrue(manager.isActive)
    }

    func test_toggleDeactivatesWhenActive() {
        let manager = makeManager()
        manager.activate(duration: nil)
        XCTAssertTrue(manager.isActive)

        manager.toggle()

        XCTAssertFalse(manager.isActive)
    }

    func test_toggleUsesCurrentMode() {
        let manager = makeManager()

        // Set mode to systemAndDisplay, deactivate, then toggle
        manager.activate(duration: nil, mode: .systemAndDisplay)
        manager.deactivate()
        XCTAssertEqual(manager.mode, .systemAndDisplay)

        manager.toggle()

        XCTAssertTrue(manager.isActive)
        XCTAssertEqual(manager.mode, .systemAndDisplay)
    }

    func test_toggleWithConfiguredDefaultDuration() {
        // When no default duration is set, toggle activates indefinitely
        let manager = makeManager()
        manager.toggle()
        XCTAssertTrue(manager.isActive)
        XCTAssertTrue(manager.timeRemaining.isInfinite)
        manager.deactivate()

        // Configure a default duration (5 minutes) in UserDefaults
        defaults.set(5, forKey: Constants.Defaults.noSleepDefaultDuration)
        defer {
            defaults.removeObject(forKey: Constants.Defaults.noSleepDefaultDuration)
        }

        let managerWithDefault = makeManager()
        managerWithDefault.toggle()
        XCTAssertTrue(managerWithDefault.isActive)
        // 5 minutes = 300 seconds
        XCTAssertEqual(managerWithDefault.timeRemaining, 300, accuracy: 1)
    }

    // MARK: - Multiple Activations

    func test_reactivatingWithDifferentModeUpdatesMode() {
        let manager = makeManager()
        manager.activate(duration: nil, mode: .systemOnly)
        XCTAssertEqual(manager.mode, .systemOnly)

        // Reactivate with a different mode while already active
        manager.activate(duration: nil, mode: .systemAndDisplay)

        XCTAssertTrue(manager.isActive)
        XCTAssertEqual(manager.mode, .systemAndDisplay)
    }

    func test_reactivatingWithDurationUpdatesTimeRemaining() {
        let manager = makeManager()
        manager.activate(duration: 3600)
        XCTAssertEqual(manager.timeRemaining, 3600, accuracy: 1)

        // Reactivate with a different duration while already active
        manager.activate(duration: 120)

        XCTAssertTrue(manager.isActive)
        XCTAssertEqual(manager.timeRemaining, 120, accuracy: 1)
    }

    func test_reactivatingIndefinitelyAfterTimed() {
        let manager = makeManager()
        manager.activate(duration: 3600)
        XCTAssertFalse(manager.timeRemaining.isInfinite)

        // Switch from timed to indefinite while already active
        manager.activate(duration: nil)

        XCTAssertTrue(manager.isActive)
        XCTAssertTrue(manager.timeRemaining.isInfinite)
    }

    // MARK: - timeRemaining Computation

    func test_timeRemainingIsZeroWhenInactive() {
        let manager = makeManager()

        // Never activated
        XCTAssertEqual(manager.timeRemaining, 0)

        // After activation and deactivation
        manager.activate(duration: 60)
        manager.deactivate()
        XCTAssertEqual(manager.timeRemaining, 0)
    }

    func test_timeRemainingDecreasesOverTime() async throws {
        let manager = makeManager()
        manager.activate(duration: 10)

        let firstReading = manager.timeRemaining

        clock = clock.addingTimeInterval(0.2)

        let secondReading = manager.timeRemaining

        XCTAssertLessThan(secondReading, firstReading)
        XCTAssertGreaterThan(secondReading, 0)
    }

    // MARK: - SleepMode Codable

    func test_sleepModeCodableRoundTrip() throws {
        let modes: [SleepMode] = [.systemOnly, .systemAndDisplay]

        for mode in modes {
            let encoded = try JSONEncoder().encode(mode)
            let decoded = try JSONDecoder().decode(SleepMode.self, from: encoded)
            XCTAssertEqual(decoded, mode, "Round-trip failed for \(mode.rawValue)")
        }
    }

    func test_sleepModeRawValues() {
        XCTAssertEqual(SleepMode.systemOnly.rawValue, "systemOnly")
        XCTAssertEqual(SleepMode.systemAndDisplay.rawValue, "systemAndDisplay")
    }

    func test_sleepModeDecodingInvalidRawValueReturnsNil() {
        let invalidMode = SleepMode(rawValue: "invalidMode")
        XCTAssertNil(invalidMode)

        let emptyMode = SleepMode(rawValue: "")
        XCTAssertNil(emptyMode)
    }
}