import AppKit
import ApplicationServices
import Combine
import Foundation
import os.log

// MARK: - NoSleepManager
// Manages NoSleep state: activates/deactivates sleep prevention, runs a
// countdown timer, and respects the "deactivate on manual sleep" preference.

@MainActor
public final class NoSleepManager: ObservableObject {
    @Published public private(set) var isActive = false
    @Published public private(set) var mode: SleepMode = .systemOnly

    private static let logger = Logger(subsystem: "com.businessbar.app", category: "NoSleep")

    /// Absolute end time; `.distantFuture` when duration is infinite, `.distantPast` when inactive.
    private var endTime: Date = .distantPast

    /// Computed on-demand — avoids a 1 Hz timer that would wake the CPU every second.
    public var timeRemaining: TimeInterval {
        guard isActive else { return 0 }
        if endTime == .distantFuture { return .infinity }
        return max(0, endTime.timeIntervalSince(now()))
    }

    private let defaults: UserDefaults
    private let notifications: NotificationCenter
    private let workspace: NotificationCenter
    private let trust: () -> Bool
    private let now: () -> Date
    private let schedule: (TimeInterval, @escaping () -> Void) -> Timer
    private let activateSleep: (SleepMode) -> Void
    private let deactivateSleep: () -> Void
    private let startActivity: () -> Void
    private let stopActivity: () -> Void
    private let lidSleep: LidSleepSuppressor
    private let thermalState: () -> ProcessInfo.ThermalState
    private var durationTimer: Timer?
    private var thermalObserver: NSObjectProtocol?
    /// True while thermal pressure has paused the sleep blocking. The session
    /// stays active, only the blocks are lifted so the Mac can cool down.
    private var thermallySuspended = false
    private var cancellables = Set<AnyCancellable>()
    private var lastFeatureState: Bool
    private var isFeatureEnabled: Bool {
        if let value = defaults.object(forKey: Constants.Defaults.featureNoSleep) as? Bool {
            return value
        }
        return true
    }

    // MARK: - Lifecycle

    public init(defaults: UserDefaults = .standard,
                notifications: NotificationCenter = .default,
                workspace: NotificationCenter = NSWorkspace.shared.notificationCenter,
                trust: @escaping () -> Bool = { AXIsProcessTrusted() },
                now: @escaping () -> Date = Date.init,
                schedule: @escaping (TimeInterval, @escaping () -> Void) -> Timer = { interval, action in
                    Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { _ in action() }
                },
                activateSleep: ((SleepMode) -> Void)? = nil,
                deactivateSleep: (() -> Void)? = nil,
                startActivity: (() -> Void)? = nil,
                stopActivity: (() -> Void)? = nil,
                lidSleep: LidSleepSuppressor = .live,
                thermalState: @escaping () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState }) {
        precondition((activateSleep == nil) == (deactivateSleep == nil), "activateSleep and deactivateSleep must be supplied together")
        precondition((startActivity == nil) == (stopActivity == nil), "startActivity and stopActivity must be supplied together")
        self.lidSleep = lidSleep
        self.thermalState = thermalState
        self.defaults = defaults
        self.notifications = notifications
        self.workspace = workspace
        self.trust = trust
        self.now = now
        self.schedule = schedule
        let sleep = activateSleep == nil || deactivateSleep == nil ? SleepManager(workspace: workspace) : nil
        self.activateSleep = activateSleep ?? { sleep?.activate(mode: $0) }
        self.deactivateSleep = deactivateSleep ?? { sleep?.deactivate() }
        let activity = startActivity == nil || stopActivity == nil ? ActivitySimulator(defaults: defaults) : nil
        self.startActivity = startActivity ?? { activity?.startSimulation() }
        self.stopActivity = stopActivity ?? { activity?.stopSimulation() }
        self.lastFeatureState = defaults.object(forKey: Constants.Defaults.featureNoSleep) as? Bool ?? true
        loadSettings()
        setupSleepObserver()
        setupSimulateActivityObserver()
        setupLidClosedObserver()
        setupThermalObserver()
        setupFeatureObserver()
    }

    deinit {
        durationTimer?.invalidate()
        if let thermalObserver {
            NotificationCenter.default.removeObserver(thermalObserver)
        }
        let cleanup = deactivateSleep
        let stop = stopActivity
        Task { @MainActor in
            cleanup()
            stop()
        }
    }

    // MARK: - Public API

    public func activate(duration: TimeInterval?, mode: SleepMode? = nil) {
        guard isFeatureEnabled else {
            Self.logger.info("activate ignored — NoSleep feature disabled")
            return
        }
        if let mode {
            self.mode = mode
        }

        stopTimers()
        isActive = true
        activateSleep(self.mode)

        if let duration {
            endTime = now().addingTimeInterval(duration)
            startDurationTimer(duration: duration)
            Self.logger.info("Activated — mode: \(self.mode.rawValue), duration: \(Int(duration))s")
        } else {
            endTime = .distantFuture
            Self.logger.info("Activated — mode: \(self.mode.rawValue), duration: infinite")
        }

        // Apply simulate-activity preference (observer handles live toggling;
        // calling it here covers activation from a cold start).
        applySimulateActivityPreference()
        applyThermalPolicy()
        applyLidClosedFlag()
    }

    public func deactivate() {
        Self.logger.info("Deactivating")
        isActive = false
        endTime = .distantPast
        thermallySuspended = false
        stopTimers()
        deactivateSleep()
        stopActivity()
        clearLidClosedFlag()
    }

    public func toggle() {
        guard isFeatureEnabled else {
            Self.logger.info("toggle ignored — NoSleep feature disabled")
            return
        }
        if isActive {
            deactivate()
        } else {
            // Use the configured default duration. 0 = infinite (nil).
            let defaultMinutes = defaults.integer(forKey: Constants.Defaults.noSleepDefaultDuration)
            let duration: TimeInterval? = defaultMinutes > 0 ? TimeInterval(defaultMinutes) * 60 : nil
            activate(duration: duration, mode: mode)
        }
    }

    // MARK: - Private timers

    private func startDurationTimer(duration: TimeInterval) {
        durationTimer?.invalidate()
        durationTimer = schedule(duration) { [weak self] in
            Task { @MainActor [weak self] in
                self?.deactivate()
            }
        }
    }

    private func stopTimers() {
        durationTimer?.invalidate()
        durationTimer = nil
    }

    // MARK: - Activity simulation preference observer

    /// Watches for changes to the "simulate activity" UserDefault while NoSleep is running.
    /// Uses `Task { @MainActor in }` so the call properly hops to this actor; without it
    /// the Combine sink closure is non-isolated and the @MainActor method is silently dropped.
    private func setupSimulateActivityObserver() {
        notifications
            .publisher(for: .noSleepSimulateActivityChanged)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.applySimulateActivityPreference()
                }
            }
            .store(in: &cancellables)
    }

    private func setupFeatureObserver() {
        notifications
            .publisher(for: .businessBarPreferencesDidChange)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let current = self.isFeatureEnabled
                    if current != self.lastFeatureState {
                        self.lastFeatureState = current
                        if !current {
                            self.deactivate()
                        }
                    }
                }
            }
            .store(in: &cancellables)
    }

    /// True when the Mac is under enough thermal pressure that sleep must be
    /// allowed through. `disablesleep` blocks every sleep trigger including
    /// the thermal one, so the flag is dropped while this holds: the lid
    /// still does not sleep the Mac at nominal and fair, but serious or
    /// critical heat wins over the lid-closed hold. Compared by raw value so
    /// any state Apple adds above critical also counts as hot, the safe side.
    ///
    /// The cutoff is `serious`, not `fair`: `fair` is the normal state of a
    /// Mac under sustained load and would drop the hold during ordinary work,
    /// while `serious` is the first state macOS reports as pressure it wants
    /// to act on.
    private var thermalPressureBlocksLidHold: Bool {
        thermalState().rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }

    /// Apply the current `noSleepLidClosed` preference.
    ///
    /// The kernel flag is only written while NoSleep is active: the tickbox
    /// states intent, activation puts it into effect. Internal so `NoSleepTab`
    /// can call it directly via onChange, the same pattern as activity
    /// simulation.
    public func applyLidClosedFlag() {
        guard isFeatureEnabled, isActive else { return }
        guard defaults.bool(forKey: Constants.Defaults.noSleepLidClosed) else {
            clearLidClosedFlag()
            return
        }
        // Heat wins over the lid-closed hold: drop the flag so macOS can sleep.
        guard !thermalPressureBlocksLidHold else {
            Self.logger.warning("lid-closed keep awake paused: thermal pressure")
            clearLidClosedFlag()
            return
        }
        guard lidSleep.hasAccess else {
            Self.logger.warning("lid-closed keep awake skipped: sudoers rule missing")
            return
        }
        // Claim it before writing. A kill after the kernel write then always
        // leaves a marker behind, and the marker is what reconcile trusts when
        // the tickbox still wants the hold.
        defaults.set(true, forKey: Constants.Defaults.noSleepLidClosedApplied)
        if !lidSleep.setEnabled(true) {
            defaults.set(false, forKey: Constants.Defaults.noSleepLidClosedApplied)
        }
    }

    /// Clears the kernel flag when this app is the one that set it, or when
    /// launch found the flag set with the tickbox off. A flag someone set by
    /// hand while the hold is on is left alone.
    public func clearLidClosedFlag() {
        guard defaults.bool(forKey: Constants.Defaults.noSleepLidClosedApplied) else { return }
        defaults.set(false, forKey: Constants.Defaults.noSleepLidClosedApplied)
        lidSleep.setEnabled(false)
    }

    /// Clears a flag left set by a previous run that did not shut down
    /// cleanly. Runs at launch, before any activation, so the next launch
    /// releases a flag the last run could not clear.
    ///
    /// Reconcile acts on two signals: the marker, meaning a past run wrote the
    /// flag, or the kernel reporting the flag while the tickbox is off, a state
    /// no hold the user asked for can reach.
    public func reconcileLidClosedFlag() {
        guard !isActive else { return }
        let recorded = defaults.bool(forKey: Constants.Defaults.noSleepLidClosedApplied)
        let unclaimed = lidSleep.isFlagSet && !defaults.bool(forKey: Constants.Defaults.noSleepLidClosed)
        guard recorded || unclaimed else { return }
        Self.logger.info("Clearing lid-closed flag left by a previous run")
        // clearLidClosedFlag gates on the marker, so adopt an unclaimed flag first.
        if !recorded {
            defaults.set(true, forKey: Constants.Defaults.noSleepLidClosedApplied)
        }
        clearLidClosedFlag()
    }

    // MARK: - Lid-closed preference observer

    private func setupLidClosedObserver() {
        notifications
            .publisher(for: .noSleepLidClosedChanged)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.applyLidClosedFlag()
                }
            }
            .store(in: &cancellables)
    }

    /// Watches thermal pressure so the sleep blocking releases when the Mac
    /// runs hot and comes back once it cools down.
    private func setupThermalObserver() {
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.applyThermalPolicy()
            }
        }
    }

    /// Lift every sleep block while the Mac is too hot, put it back on cooling.
    ///
    /// Both blocks are lifted: the IOKit assertion NoSleep holds for idle sleep
    /// and the `pmset disablesleep` flag the lid-closed hold sets. The session
    /// itself stays active so the timer and the menu keep their state, and a
    /// cool-down resumes the blocks without the user touching anything.
    /// Internal so `NoSleepTab` and the coverage scenarios can drive it.
    func applyThermalPolicy() {
        let hot = thermalPressureBlocksLidHold
        guard hot != thermallySuspended else { return }
        guard isActive else {
            thermallySuspended = false
            return
        }
        thermallySuspended = hot
        if hot {
            Self.logger.warning("Thermal pressure: releasing sleep blocks until the Mac cools")
            deactivateSleep()
            stopActivity()
            clearLidClosedFlag()
        } else {
            Self.logger.info("Thermal pressure eased: restoring sleep blocks")
            activateSleep(mode)
            applySimulateActivityPreference()
            applyLidClosedFlag()
        }
    }

    /// Apply the current `noSleepSimulateActivity` preference.
    /// Internal so `NoSleepTab` can call it directly via onChange (most reliable path).
    public func applySimulateActivityPreference() {
        guard isFeatureEnabled else {
            stopActivity()
            return
        }
        let shouldSimulate = defaults.bool(forKey: Constants.Defaults.noSleepSimulateActivity)
        Self.logger.info("applySimulateActivityPreference — isActive: \(self.isActive), shouldSimulate: \(shouldSimulate)")
        guard isActive else { return }
        if shouldSimulate {
            guard trust() else {
                Self.logger.warning("simulate activity skipped — accessibility permission missing")
                stopActivity()
                return
            }
            // Always stop first so a changed check interval takes effect immediately.
            stopActivity()
            startActivity()
        } else {
            stopActivity()
        }
    }

    // MARK: - Sleep detection

    private func setupSleepObserver() {
        workspace
            .publisher(for: NSWorkspace.willSleepNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleSystemWillSleep()
            }
            .store(in: &cancellables)
    }

    func handleSystemWillSleep() {
        let shouldDeactivate = defaults.bool(
            forKey: Constants.Defaults.noSleepDeactivateOnSleep
        )
        guard shouldDeactivate && isActive else { return }
        Self.logger.info("System will sleep — deactivating NoSleep")
        deactivate()
    }

    // MARK: - Persistence

    private func loadSettings() {
        if let modeString = defaults.string(forKey: Constants.Defaults.noSleepSleepMode),
           let savedMode = SleepMode(rawValue: modeString) {
            mode = savedMode
        }
    }
}
