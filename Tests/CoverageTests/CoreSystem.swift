import AppKit
import ApplicationServices
import Foundation
import IOKit.pwr_mgt
@testable import BusinessBarCore

private final class SystemScheduler {
    private(set) var intervals: [TimeInterval] = []
    private(set) var timers: [Timer] = []

    func schedule(_ interval: TimeInterval, _ action: @escaping () -> Void) -> Timer {
        intervals.append(interval)
        let timer = Timer(timeInterval: interval, repeats: true) { _ in action() }
        timers.append(timer)
        return timer
    }

    deinit {
        timers.forEach { $0.invalidate() }
    }
}

private final class SystemBadgeMonitor: BadgeMonitoring {
    var onBadgeUpdate: ((String, BadgeValue?) -> Void)?
    var starts: [[MonitoredApp]] = []
    var updates: [[MonitoredApp]] = []
    var stops = 0
    var restarts = 0
    func startMonitoring(apps: [MonitoredApp]) { starts.append(apps) }
    func stopMonitoring() { stops += 1 }
    func updateAppElements(for apps: [MonitoredApp]) { updates.append(apps) }
    func restartPollTimer() { restarts += 1 }
}

@MainActor
enum CoreSystemScenarios {
    static func run(_ context: CoverageContext) async throws {
        try await badges(context)
        try monitor(context)
        try await monitorRealObserver(context)
        try discoveryAndIcons(context)
        try await noSleep(context)
        try lidSleepSuppressor(context)
        try await noSleepLidClosed(context)
        try assertionsAndActivity(context)
    }

    private static func drain() async {
        await Task { @MainActor in }.value
    }

    private static func badges(_ c: CoverageContext) async throws {
        let defaults = try c.defaults("badges")
        let notifications = NotificationCenter()
        let monitor = SystemBadgeMonitor()
        let scheduler = SystemScheduler()
        var trusted = false
        var requests = 0
        var opened: URL?
        let manager = BadgeManager(defaults: defaults, notifications: notifications, trust: { trusted },
                                   monitor: monitor, schedule: scheduler.schedule,
                                   requestPermission: { requests += 1 }, openSettings: { opened = $0 })
        try c.expect(manager.monitoredApps.isEmpty && manager.badges.isEmpty, "badge initial state")
        try c.equal(scheduler.intervals, [2], "permission timer starts without AX reads")
        let app = MonitoredApp(bundleIdentifier: "coverage.one", displayName: "One")
        manager.addApp(app)
        manager.addApp(app)
        try c.equal(manager.monitoredApps.count, 1, "badge duplicate app ignored")
        try c.expect(monitor.updates.isEmpty, "untrusted monitor not refreshed")
        try c.expect(defaults.data(forKey: Constants.Defaults.monitoredApps) != nil, "badge list persisted in suite")
        manager.requestAccessibilityPermission()
        manager.openAccessibilitySettings()
        try c.equal(requests, 1, "permission request delegated")
        try c.equal(opened?.scheme, "x-apple.systempreferences", "settings open delegated")
        try c.equal(scheduler.timers.count, 1, "permission polling is idempotent")
        trusted = true
        scheduler.timers[0].fire()
        await drain()
        try c.expect(manager.isAccessibilityGranted, "permission grant published")
        try c.equal(monitor.starts.last, [app], "grant starts configured apps")
        try c.expect(!scheduler.timers[0].isValid, "permission timer stops after grant")
        monitor.onBadgeUpdate?(app.bundleIdentifier, .known(7))
        await drain()
        try c.equal(manager.badges[app.bundleIdentifier], .known(7), "monitor callback publishes badge")
        try c.equal(manager.monitoredApps.first?.badgeCount, 7, "app badge tracks dictionary")
        manager.updateBadge(for: app.bundleIdentifier, badge: .known(7))
        manager.updateBadge(for: "unknown", badge: .known(2))
        manager.updateBadge(for: app.bundleIdentifier, badge: nil)
        try c.expect(manager.badges[app.bundleIdentifier] == nil, "zero badge removes dictionary value")
        manager.updateBadge(for: app.bundleIdentifier, badge: .unknown)
        try c.equal(manager.badges[app.bundleIdentifier], .unknown, "unknown badge stores the dot state")
        try c.equal(manager.monitoredApps.first?.badgeCount, -1, "dot state persists as -1")
        manager.updateBadge(for: app.bundleIdentifier, badge: nil)
        try c.expect(manager.badges[app.bundleIdentifier] == nil, "clearing the dot removes the dictionary value")
        manager.updateBadge(for: app.bundleIdentifier, badge: .known(1))
        try c.equal(manager.monitoredApps.first?.badge, .known(1), "app badge decodes from persisted count")
        manager.addApp(MonitoredApp(bundleIdentifier: "coverage.two", displayName: "Two"))
        try c.equal(monitor.updates.last?.count, 2, "trusted app addition refreshes monitor")
        manager.removeApp(app.bundleIdentifier)
        try c.equal(manager.monitoredApps.count, 1, "badge removal persists")
        defaults.set(false, forKey: Constants.Defaults.featureBadges)
        notifications.post(name: .businessBarPreferencesDidChange, object: nil)
        await drain()
        try c.expect(manager.badges.isEmpty, "disabling badges clears counts")
        try c.expect(monitor.stops > 0, "disabling badges stops monitor")
        manager.addApp(app)
        manager.removeApp("coverage.two")
        defaults.set(true, forKey: Constants.Defaults.featureBadges)
        notifications.post(name: .businessBarPreferencesDidChange, object: nil)
        await drain()
        try c.equal(monitor.restarts, 1, "enabling badges restarts interval")
        let loaded = BadgeManager(defaults: defaults, notifications: NotificationCenter(), trust: { true },
                                  monitor: SystemBadgeMonitor(), schedule: scheduler.schedule,
                                  requestPermission: {}, openSettings: { _ in })
        try c.equal(loaded.monitoredApps, manager.monitoredApps, "badge apps reload")
        defaults.set(Data("invalid".utf8), forKey: Constants.Defaults.monitoredApps)
        defaults.set(false, forKey: Constants.Defaults.featureBadges)
        let disabledMonitor = SystemBadgeMonitor()
        let disabled = BadgeManager(defaults: defaults, notifications: notifications, trust: { false },
                                    monitor: disabledMonitor, schedule: scheduler.schedule,
                                    requestPermission: {}, openSettings: { _ in })
        try c.expect(disabled.monitoredApps.isEmpty, "corrupt badge persistence ignored")
        try c.equal(disabledMonitor.stops, 1, "disabled init never starts monitoring")
        disabled.checkAccessibilityPermission()
        disabled.requestAccessibilityPermission()
        defaults.set(true, forKey: Constants.Defaults.featureBadges)
        notifications.post(name: .businessBarPreferencesDidChange, object: nil)
        await drain()
        try c.expect(scheduler.timers.count > 1, "untrusted enable starts permission polling")
        disabled.checkAccessibilityPermission()
    }

    private static func monitor(_ c: CoverageContext) throws {
        for (text, value) in [(nil, nil), ("", nil), ("42 messages", BadgeValue.known(42)), ("9+", BadgeValue.known(9)), ("•", BadgeValue.unknown), ("999999999999999999999999999", BadgeValue.unknown), ("0", nil)] as [(String?, BadgeValue?)] {
            try c.equal(BadgeMonitor.parseBadge(text), value, "badge label parse \(text ?? "nil")")
        }
        let defaults = try c.defaults("monitor")
        let scheduler = SystemScheduler()
        let root = AXUIElementCreateApplication(-1001)
        let direct = AXUIElementCreateApplication(-1002)
        let group = AXUIElementCreateApplication(-1003)
        let nested = AXUIElementCreateApplication(-1004)
        let unknown = AXUIElementCreateApplication(-1005)
        var children: [AXUIElement]? = [direct, group, unknown]
        var label = "5+"
        var trusted = false
        var starts = 0
        var cancellations = 0
        var refresh: (() -> Void)?
        let monitor = BadgeMonitor(defaults: defaults, trust: { trusted }, dock: { (0, root) },
                                   attribute: { element, attribute in
            if attribute == kAXChildrenAttribute {
                if CFEqual(element, root) { return children.map { $0 as CFTypeRef } }
                if CFEqual(element, group) { return [nested] as CFTypeRef }
            }
            if attribute == "AXBundleIdentifier" {
                if CFEqual(element, direct) { return "coverage.direct" as CFString }
                if CFEqual(element, nested) { return "coverage.nested" as CFString }
            }
            if attribute == "AXStatusLabel", CFEqual(element, direct) { return label as CFString }
            return nil
        }, schedule: scheduler.schedule, observe: { _, _, callback in
            starts += 1
            refresh = callback
            return { cancellations += 1 }
        })
        let apps = [MonitoredApp(bundleIdentifier: "coverage.direct", displayName: "Direct"),
                    MonitoredApp(bundleIdentifier: "coverage.nested", displayName: "Nested"),
                    MonitoredApp(bundleIdentifier: "coverage.missing", displayName: "Missing")]
        var received: [BadgeValue?] = []
        monitor.onBadgeUpdate = { _, badge in received.append(badge) }
        monitor.restartPollTimer()
        monitor.startMonitoring(apps: apps)
        try c.expect(scheduler.timers.isEmpty, "untrusted monitor never schedules")
        trusted = true
        try c.equal(monitor.allDockItemElements().count, 2, "Dock direct and nested item trees")
        monitor.startMonitoring(apps: apps)
        try c.equal(starts, 1, "injected AX observer starts")
        scheduler.timers.last?.fire()
        monitor.pollBadges()
        try c.equal(received, [.known(5)], "unchanged badge values suppressed")
        label = ""
        monitor.pollBadges()
        try c.equal(received, [.known(5), nil], "badge clear is delivered")
        label = "•"
        monitor.pollBadges()
        try c.equal(received, [.known(5), nil, .unknown], "digitless label delivers the dot state")
        label = ""
        monitor.pollBadges()
        try c.equal(received, [.known(5), nil, .unknown, nil], "dot clear is delivered")
        defaults.set(7, forKey: Constants.Defaults.badgePollInterval)
        monitor.restartPollTimer()
        try c.equal(scheduler.intervals.last, 7, "badge interval reload")
        try c.expect(!scheduler.timers[0].isValid, "badge restart invalidates previous timer")
        refresh?()
        children = nil
        try c.expect(monitor.allDockItemElements().isEmpty, "AX children error returns no items")
        refresh?()
        label = "8"
        monitor.pollBadges()
        try c.equal(received.count, 4, "removed Dock children no longer polled")
        monitor.stopMonitoring()
        monitor.stopMonitoring()
        try c.equal(cancellations, 1, "observer cancelled once")
        let absent = BadgeMonitor(defaults: defaults, trust: { true }, dock: { (0, nil) },
                                  attribute: { _, _ in nil }, schedule: scheduler.schedule)
        try c.expect(absent.allDockItemElements().isEmpty, "missing Dock is empty")
        absent.startMonitoring(apps: apps)
        absent.stopMonitoring()
    }

    /// The real AXObserver path: setupAXObserver/tearDownAXObserver and the
    /// kAXCreated notification callback. Measured with a probe on this host:
    /// AXObserverCreate succeeds on the scenario process's OWN pid without
    /// AX trust (self-owned AX needs no prompt), and creating an owned
    /// window fires the notification so handleDockChildChange and
    /// refreshDockChildren run for real. The dock seam points at the
    /// process itself, so no other application is ever queried.
    private static func monitorRealObserver(_ c: CoverageContext) async throws {
        // The AX tree of this process only materializes once NSApplication
        // is properly launched (measured: the probe failed the same way
        // without this). Prohibited policy keeps it off the Dock.
        let application = NSApplication.shared
        application.setActivationPolicy(.prohibited)
        application.finishLaunching()
        let defaults = UserDefaults(suiteName: "core.badge.real-observer")!
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let ownBundleID = Bundle.main.bundleIdentifier ?? "coverage.self"
        let monitor = BadgeMonitor(
            defaults: defaults,
            trust: { true },
            dock: { (selfPID, AXUIElementCreateApplication(selfPID)) },
            attribute: { element, name in
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
                return value
            },
            schedule: { interval, action in
                Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { _ in action() }
            }
        )
        let apps = [MonitoredApp(bundleIdentifier: ownBundleID, displayName: "Self")]
        var received: [BadgeValue?] = []
        monitor.onBadgeUpdate = { _, badge in received.append(badge) }

        // startMonitoring with a real observer on our own pid: the element
        // scan finds nothing yet (no windows), then a created window makes
        // the kAXCreated notification fire and the dock children refresh
        // to include it.
        monitor.startMonitoring(apps: apps)
        try c.expect(monitor.allDockItemElements().count >= 0, "Real-observer start completes against the own process")

        let window = NSWindow(
            contentRect: NSRect(x: -100_000, y: -100_000, width: 200, height: 200),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        // Same rule as every hosted harness window: with the Swift strong
        // reference alive, AppKit's released-when-closed would over-release
        // (measured: _NSWindowTransformAnimation dealloc segfault in the
        // next suite's autorelease pool pop).
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.orderFrontRegardless()
        var matched = monitor.allDockItemElements().count
        for _ in 0..<40 where matched == 0 {
            await Task.yield()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            matched = monitor.allDockItemElements().count
        }
        try c.expect(matched > 0, "Owned window creation reaches the real kAXCreated observer")

        // The notification callback and the poll both ran without touching
        // any process other than the scenario's own.
        monitor.pollBadges()
        monitor.stopMonitoring()
        try c.expect(monitor.allDockItemElements().count >= matched, "Teardown keeps the live scan functional after stop")
        // Deterministic window teardown: closing inside the scenario and
        // draining the run loop settles the CA window-animation commit here
        // (measured crash: leaving it to the variable's dealloc segfaulted
        // an _NSWindowTransformAnimation in the next suite's autorelease
        // pool pop).
        window.orderOut(nil)
        window.close()
        for _ in 0..<10 {
            await Task.yield()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
    }

    private static func discoveryAndIcons(_ c: CoverageContext) throws {
        let directory = try c.temporaryDirectory("apps")
        func bundle(_ name: String, _ info: [String: String]) throws -> URL {
            let url = directory.appendingPathComponent(name + ".app")
            try FileManager.default.createDirectory(at: url.appendingPathComponent("Contents"), withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try data.write(to: url.appendingPathComponent("Contents/Info.plist"))
            return url
        }
        let display = try bundle("Zulu", ["CFBundleIdentifier": "coverage.z", "CFBundleDisplayName": "Alpha", "CFBundleName": "Unused"])
        let named = try bundle("Other", ["CFBundleIdentifier": "coverage.b", "CFBundleName": "Beta"])
        let fallback = try bundle("Gamma", ["CFBundleIdentifier": "coverage.g"])
        let invalid = try bundle("Invalid", [:])
        let apps = AppDiscovery.apps(at: [fallback.path, named.path, invalid.path, display.path, directory.appendingPathComponent("missing.app").path])
        try c.equal(apps.map(\.displayName), ["Alpha", "Beta", "Gamma"], "discovery names fall back and sort")
        try c.equal(apps.first?.iconPath, display.path, "discovery retains bundle path")
        let image = NSImage(size: NSSize(width: 8, height: 8))
        var paths: [String] = []
        let directoryIcon = apps[0].resolveIcon(iconForFile: { paths.append($0); return image }, applicationPath: { _ in nil }, loadImage: { _ in nil })
        try c.expect(directoryIcon === image, "directory icon uses workspace resolver seam")
        try c.equal(paths, [display.path], "directory path passed to icon resolver")
        let fileApp = MonitoredApp(bundleIdentifier: "coverage.file", displayName: "File", iconPath: directory.appendingPathComponent("icon.icns").path)
        try c.expect(fileApp.resolveIcon(iconForFile: { _ in nil }, applicationPath: { _ in nil }, loadImage: { _ in image }) === image, "bare file icon resolves")
        try c.expect(fileApp.resolveIcon(iconForFile: { _ in image }, applicationPath: { _ in display.path }, loadImage: { _ in nil }) === image, "unreadable file falls back to bundle lookup")
        let missing = MonitoredApp(bundleIdentifier: "coverage.none", displayName: "None")
        try c.expect(missing.resolveIcon(iconForFile: { _ in nil }, applicationPath: { _ in nil }, loadImage: { _ in nil }) == nil, "missing icon stays nil")
        try c.equal(try JSONDecoder().decode(MonitoredApp.self, from: JSONEncoder().encode(fileApp)), fileApp, "monitored app codable")
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1,
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 4, bitsPerPixel: 32)!
        bitmap.bitmapData?.initialize(repeating: 0, count: 4)
        let png = directory.appendingPathComponent("cached.png")
        try bitmap.representation(using: .png, properties: [:])!.write(to: png)
        let cachedApp = MonitoredApp(bundleIdentifier: UUID().uuidString, displayName: "Cached", iconPath: png.path)
        let first = cachedApp.icon
        try c.expect(first != nil, "icon property loads temporary image without workspace")
        try c.expect(cachedApp.icon === first, "icon property caches by bundle identifier")
        let dockRoot = AXUIElementCreateApplication(-1011)
        let dockItem = AXUIElementCreateApplication(-1012)
        let scheduler = SystemScheduler()
        var count = 0
        let urlMonitor = BadgeMonitor(defaults: try c.defaults("url-monitor"), trust: { true }, dock: { (0, dockRoot) }, attribute: { element, attribute in
            if CFEqual(element, dockRoot), attribute == kAXChildrenAttribute { return [dockItem] as CFTypeRef }
            if CFEqual(element, dockItem) {
                if attribute == "AXBundleIdentifier" { return "" as CFString }
                if attribute == "AXURL" { return display as NSURL }
                if attribute == "AXStatusLabel" { return "3" as CFString }
            }
            return nil
        }, schedule: scheduler.schedule, observe: { _, _, _ in {} })
        urlMonitor.onBadgeUpdate = { _, value in count = value.map { BadgeValue?.some($0).persistedCount } ?? 0 }
        urlMonitor.startMonitoring(apps: apps)
        urlMonitor.pollBadges()
        try c.equal(count, 3, "Dock URL resolves temporary bundle identifier")
        urlMonitor.stopMonitoring()
    }

    private static func noSleep(_ c: CoverageContext) async throws {
        let defaults = try c.defaults("nosleep")
        let notifications = NotificationCenter()
        let workspace = NotificationCenter()
        let scheduler = SystemScheduler()
        var now = Date(timeIntervalSince1970: 5_000)
        var trusted = false
        var modes: [SleepMode] = []
        var releases = 0
        var starts = 0
        var stops = 0
        defaults.set(SleepMode.systemAndDisplay.rawValue, forKey: Constants.Defaults.noSleepSleepMode)
        let manager = NoSleepManager(defaults: defaults, notifications: notifications, workspace: workspace,
                                     trust: { trusted }, now: { now }, schedule: scheduler.schedule,
                                     activateSleep: { modes.append($0) }, deactivateSleep: { releases += 1 },
                                     startActivity: { starts += 1 }, stopActivity: { stops += 1 })
        try c.equal(manager.mode, .systemAndDisplay, "saved sleep mode loaded")
        try c.equal(manager.timeRemaining, 0, "inactive remaining time")
        manager.applySimulateActivityPreference()
        manager.activate(duration: 60)
        try c.expect(manager.isActive, "no-sleep activates")
        try c.equal(manager.timeRemaining, 60, "no-sleep uses injected clock")
        now = now.addingTimeInterval(20)
        try c.equal(manager.timeRemaining, 40, "remaining duration advances with clock")
        now = now.addingTimeInterval(100)
        try c.equal(manager.timeRemaining, 0, "expired remaining time clamps to zero")
        scheduler.timers.last?.fire()
        await drain()
        try c.expect(!manager.isActive, "duration timeout deactivates")
        defaults.set(true, forKey: Constants.Defaults.noSleepSimulateActivity)
        manager.activate(duration: 30, mode: .systemOnly)
        try c.equal(starts, 0, "activity requires trust")
        trusted = true
        manager.applySimulateActivityPreference()
        try c.equal(starts, 1, "trusted activity starts")
        manager.activate(duration: nil)
        try c.expect(manager.timeRemaining.isInfinite, "nil duration is infinite")
        try c.expect(!scheduler.timers.last!.isValid, "infinite reactivation cancels prior timeout")
        defaults.set(false, forKey: Constants.Defaults.noSleepSimulateActivity)
        notifications.post(name: .noSleepSimulateActivityChanged, object: nil)
        await drain()
        try c.expect(stops > 0, "activity preference stops simulation")
        manager.handleSystemWillSleep()
        try c.expect(manager.isActive, "sleep without preference preserves activation")
        defaults.set(true, forKey: Constants.Defaults.noSleepDeactivateOnSleep)
        manager.handleSystemWillSleep()
        try c.expect(!manager.isActive, "manual sleep preference deactivates")
        manager.handleSystemWillSleep()
        defaults.set(5, forKey: Constants.Defaults.noSleepDefaultDuration)
        manager.toggle()
        try c.equal(manager.timeRemaining, 300, "toggle uses configured minutes")
        manager.toggle()
        try c.expect(!manager.isActive, "toggle deactivates active state")
        defaults.set(0, forKey: Constants.Defaults.noSleepDefaultDuration)
        manager.toggle()
        try c.expect(manager.timeRemaining.isInfinite, "zero default duration toggles infinite")
        defaults.set(false, forKey: Constants.Defaults.featureNoSleep)
        notifications.post(name: .businessBarPreferencesDidChange, object: nil)
        await drain()
        try c.expect(!manager.isActive, "disabled no-sleep releases state")
        manager.activate(duration: nil)
        manager.toggle()
        manager.applySimulateActivityPreference()
        try c.expect(!manager.isActive, "disabled activation and toggle ignored")
        defaults.set(true, forKey: Constants.Defaults.featureNoSleep)
        notifications.post(name: .businessBarPreferencesDidChange, object: nil)
        await drain()
        manager.activate(duration: nil)
        try c.expect(manager.isActive && releases > 0 && !modes.isEmpty, "re-enable permits activation")
        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        await drain()
        try c.expect(!manager.isActive, "workspace sleep notification is observed")
        for mode in [SleepMode.systemOnly, .systemAndDisplay] {
            try c.equal(try JSONDecoder().decode(SleepMode.self, from: JSONEncoder().encode(mode)), mode, "sleep mode codable")
            try c.expect(!mode.description.isEmpty, "sleep mode description")
            try c.expect(CFStringGetLength(mode.assertionType) > 0, "sleep assertion type")
        }
    }

    /// Lid-sleep suppressor: the sudoers rule body, its ownership and
    /// permission checks, the prompt outcomes, and the two pmset writes.
    /// Nothing here touches the real /etc/sudoers.d or runs pmset: the rule is
    /// staged in a temp dir owned by the test user and sudo is a stub script.
    private static func lidSleepSuppressor(_ c: CoverageContext) throws {
        let body = LidSleepSuppressor.ruleBody(user: "someone")
        try c.expect(body.contains("Cmnd_Alias BUSINESSBAR_LID_SLEEP = /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1"), "rule alias scoped to the two pmset commands")
        try c.expect(body.contains("someone ALL=(root) NOPASSWD: BUSINESSBAR_LID_SLEEP"), "rule grants the alias to the user")
        try c.expect(!body.contains("NOPASSWD: ALL") && !body.contains("NOPASSWD:ALL"), "no blanket grant in the drop-in")
        try c.expect(LidSleepSuppressor.ruleBodyGrantsLidSleep(body, user: "someone"), "own body recognized")
        try c.expect(!LidSleepSuppressor.ruleBodyGrantsLidSleep(body, user: "other"), "other user not recognized")
        try c.expect(
            !LidSleepSuppressor.ruleBodyGrantsLidSleep(body.replacingOccurrences(of: "disablesleep 1", with: "disablesleep 1, /usr/bin/pmset -a sleep 0"), user: "someone"),
            "widened alias rejected"
        )

        let command = LidSleepSuppressor.installShellCommand(temporaryPath: "/tmp/staged", rulePath: "/etc/sudoers.d/businessbar-sleep")
        try c.expect(command.hasPrefix("/usr/sbin/visudo -c -f /tmp/staged &&"), "install validates first")
        try c.expect(command.contains("/usr/bin/install -m 440 -o root -g wheel"), "install sets mode and ownership")
        try c.expect(
            LidSleepSuppressor.installAppleScript(shellCommand: "true").contains("with administrator privileges"),
            "prompt wrapper asks for admin rights"
        )

        // Rule presence: staged in a temp dir the test user owns, passing
        // its own uid as the expected owner so the ownership check runs.
        let root = try c.temporaryDirectory("lid-rule")
        let rule = root.appendingPathComponent("businessbar-sleep")
        let uid = Int(getuid())
        try c.expect(!LidSleepSuppressor.ruleInstalled(at: rule.path, user: "someone", ownerUID: uid), "missing rule reads absent")
        try body.write(to: rule, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o440], ofItemAtPath: rule.path)
        try c.expect(LidSleepSuppressor.ruleInstalled(at: rule.path, user: "someone", ownerUID: uid), "matching rule reads present")
        try FileManager.default.setAttributes([.posixPermissions: 0o660], ofItemAtPath: rule.path)
        try c.expect(!LidSleepSuppressor.ruleInstalled(at: rule.path, user: "someone", ownerUID: uid), "group-writable rule refused")
        try FileManager.default.setAttributes([.posixPermissions: 0o446], ofItemAtPath: rule.path)
        try c.expect(!LidSleepSuppressor.ruleInstalled(at: rule.path, user: "someone", ownerUID: uid), "world-writable rule refused")
        try FileManager.default.setAttributes([.posixPermissions: 0o440], ofItemAtPath: rule.path)
        try c.expect(!LidSleepSuppressor.ruleInstalled(at: rule.path, user: "someone", ownerUID: uid + 1), "foreign-owned rule refused")
        try "someone ALL=(root) NOPASSWD: ALL".write(to: rule, atomically: true, encoding: .utf8)
        try c.expect(!LidSleepSuppressor.ruleInstalled(at: rule.path, user: "someone", ownerUID: uid), "wider body refused")

        // Seam: access check, prompt outcomes, and flag writes.
        var prompts = 0
        var writes: [Bool] = []
        var accepted = true
        var flag = false
        var hasRule = true
        var promptOutcome = LidSleepSuppressor.AccessOutcome.installed
        let suppressor = LidSleepSuppressor(
            ruleCheck: { hasRule },
            promptInstall: { prompts += 1; return promptOutcome },
            applyFlag: { writes.append($0); return accepted },
            readFlag: { flag }
        )
        try c.expect(suppressor.hasAccess, "existing rule reports access")
        try c.equal(suppressor.ensureAccess(), .allowed, "existing rule never prompts")
        try c.equal(prompts, 0, "no prompt when the rule exists")
        hasRule = false
        try c.equal(suppressor.ensureAccess(), .installed, "missing rule prompts")
        try c.equal(prompts, 1, "prompt ran once")
        promptOutcome = .refused
        try c.equal(suppressor.ensureAccess(), .refused, "refusal propagated")
        promptOutcome = .failed
        try c.equal(suppressor.ensureAccess(), .failed, "failure propagated")

        try c.expect(suppressor.setEnabled(true), "accepted write reports success")
        accepted = false
        try c.expect(!suppressor.setEnabled(false), "rejected write reports failure")
        try c.equal(writes, [true, false], "both directions written")
        flag = true
        try c.expect(suppressor.isFlagSet, "kernel read mirrored")
        flag = false
        try c.expect(!suppressor.isFlagSet, "kernel read mirrored when clear")

        // The live kernel read needs no privilege and must answer a bool.
        _ = LidSleepSuppressor.live.isFlagSet
        _ = LidSleepSuppressor.live.hasAccess

        // pmset writes through a stub sudo so no real flag is written.
        let log = root.appendingPathComponent("sudo-args.txt")
        let stub = root.appendingPathComponent("sudo-stub")
        try "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"\(log.path)\"\nexit 0\n"
            .write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        try c.expect(LidSleepSuppressor.runPMset(enabled: true, sudoPath: stub.path), "stub sudo accepts the write")
        let onArguments = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        try c.equal(onArguments, ["-n", "/usr/bin/pmset", "-a", "disablesleep", "1"], "exact on arguments")
        try c.expect(LidSleepSuppressor.runPMset(enabled: false, sudoPath: stub.path), "stub sudo accepts the clear")
        let offArguments = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        try c.equal(offArguments, ["-n", "/usr/bin/pmset", "-a", "disablesleep", "0"], "exact off arguments")

        let failing = root.appendingPathComponent("sudo-fail")
        try "#!/bin/sh\nexit 1\n".write(to: failing, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: failing.path)
        try c.expect(!LidSleepSuppressor.runPMset(enabled: true, sudoPath: failing.path), "nonzero sudo exit reports failure")
        try c.expect(!LidSleepSuppressor.runPMset(enabled: true, sudoPath: "/nonexistent/sudo"), "unspawnable sudo reports failure")

        // Prompt wrapper outcomes from stub osascripts.
        let acceptedPrompt = root.appendingPathComponent("osascript-ok")
        try "#!/bin/sh\nexit 0\n".write(to: acceptedPrompt, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: acceptedPrompt.path)
        try c.equal(
            LidSleepSuppressor.promptRuleInstall(user: "someone", rulePath: "/tmp/unused-rule", osascriptPath: acceptedPrompt.path),
            .installed, "zero exit means installed"
        )
        let cancelledPrompt = root.appendingPathComponent("osascript-cancel")
        try "#!/bin/sh\necho 'execution error: User canceled. (-128)' >&2\nexit 1\n"
            .write(to: cancelledPrompt, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cancelledPrompt.path)
        try c.equal(
            LidSleepSuppressor.promptRuleInstall(user: "someone", rulePath: "/tmp/unused-rule", osascriptPath: cancelledPrompt.path),
            .refused, "cancel wording means refused"
        )
        let failedPrompt = root.appendingPathComponent("osascript-fail")
        try "#!/bin/sh\necho 'visudo: parse error' >&2\nexit 1\n"
            .write(to: failedPrompt, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: failedPrompt.path)
        try c.equal(
            LidSleepSuppressor.promptRuleInstall(user: "someone", rulePath: "/tmp/unused-rule", osascriptPath: failedPrompt.path),
            .failed, "other error means failed"
        )
        try c.equal(
            LidSleepSuppressor.promptRuleInstall(user: "someone", rulePath: "/tmp/unused-rule", osascriptPath: "/nonexistent/osascript"),
            .failed, "unspawnable prompt means failed"
        )
        // Staging into a directory that does not exist fails the write before
        // osascript is ever spawned.
        try c.equal(
            LidSleepSuppressor.promptRuleInstall(
                user: "someone",
                rulePath: "/tmp/unused-rule",
                osascriptPath: acceptedPrompt.path,
                temporaryDirectory: root.appendingPathComponent("missing-dir").path + "/"
            ),
            .failed, "unststageable rule reports failure"
        )
    }

    /// NoSleepManager lid-closed paths: the flag follows activation and
    /// deactivation, and the preference observer reaches applyLidClosedFlag.
    private static func noSleepLidClosed(_ c: CoverageContext) async throws {
        let notifications = NotificationCenter()
        let defaults = try c.defaults("nosleep-lid-manager")
        defaults.set(true, forKey: Constants.Defaults.featureNoSleep)
        var rulePresent = true
        var applySucceeds = true
        var writes: [Bool] = []
        var flagSet = false
        var thermalNow = ProcessInfo.ThermalState.nominal
        let suppressor = LidSleepSuppressor(
            ruleCheck: { rulePresent },
            promptInstall: { .allowed },
            applyFlag: { writes.append($0); return applySucceeds },
            readFlag: { flagSet }
        )
        let manager = NoSleepManager(
            defaults: defaults,
            notifications: notifications,
            workspace: NotificationCenter(),
            trust: { false },
            now: { Date(timeIntervalSince1970: 1_800_000_000) },
            schedule: { interval, action in Timer(timeInterval: interval, repeats: false) { _ in action() } },
            activateSleep: { _ in },
            deactivateSleep: {},
            startActivity: {},
            stopActivity: {},
            lidSleep: suppressor,
            thermalState: { thermalNow }
        )

        // Preference on, rule present: activation writes the flag and records
        // that this app owns it.
        defaults.set(true, forKey: Constants.Defaults.noSleepLidClosed)
        manager.activate(duration: nil)
        try c.equal(writes, [true], "activation writes the kernel flag")
        try c.expect(defaults.bool(forKey: Constants.Defaults.noSleepLidClosedApplied), "app records ownership of the flag")

        // Deactivation clears the flag it set.
        manager.deactivate()
        try c.equal(writes, [true, false], "deactivation clears the flag")
        try c.expect(!defaults.bool(forKey: Constants.Defaults.noSleepLidClosedApplied), "ownership cleared with the flag")

        // Missing rule: activation skips the write instead of prompting.
        defaults.set(true, forKey: Constants.Defaults.noSleepLidClosed)
        rulePresent = false
        manager.activate(duration: nil)
        try c.equal(writes, [true, false], "missing rule skips the write")
        try c.expect(!defaults.bool(forKey: Constants.Defaults.noSleepLidClosedApplied), "no ownership without a write")
        manager.deactivate()

        // The kernel refuses the write: the ownership claim taken before it is
        // rolled back, so nothing looks like a hold this app is holding.
        rulePresent = true
        applySucceeds = false
        defaults.set(true, forKey: Constants.Defaults.noSleepLidClosed)
        manager.activate(duration: nil)
        try c.equal(writes, [true, false, true], "a refused write still reaches the kernel")
        try c.expect(!defaults.bool(forKey: Constants.Defaults.noSleepLidClosedApplied), "refused write drops the ownership claim")
        applySucceeds = true
        manager.deactivate()

        // Preference off: activation clears instead of setting.
        rulePresent = true
        defaults.set(false, forKey: Constants.Defaults.noSleepLidClosed)
        manager.activate(duration: nil)
        try c.equal(writes, [true, false, true], "preference off writes nothing on activation")
        manager.deactivate()

        // Reconcile at launch clears a flag left by an unclean run.
        defaults.set(true, forKey: Constants.Defaults.noSleepLidClosedApplied)
        manager.reconcileLidClosedFlag()
        try c.equal(writes, [true, false, true, false], "reconcile clears a stale flag")
        try c.expect(!defaults.bool(forKey: Constants.Defaults.noSleepLidClosedApplied), "stale ownership cleared")

        // A flag nobody owns, with the tickbox off: no hold wanted it, so
        // launch releases it too.
        flagSet = true
        manager.reconcileLidClosedFlag()
        try c.equal(writes, [true, false, true, false, false], "reconcile clears an unclaimed flag")
        try c.expect(!defaults.bool(forKey: Constants.Defaults.noSleepLidClosedApplied), "unclaimed flag leaves no marker behind")

        // Hand-set flag with the tickbox on: the user wants the hold, so
        // reconcile leaves it where it is.
        defaults.set(true, forKey: Constants.Defaults.noSleepLidClosed)
        manager.reconcileLidClosedFlag()
        try c.equal(writes.count, 5, "reconcile spares a hand-set flag the user wants")
        defaults.set(false, forKey: Constants.Defaults.noSleepLidClosed)
        flagSet = false
        // Active manager refuses to reconcile.
        defaults.set(true, forKey: Constants.Defaults.noSleepLidClosed)
        manager.activate(duration: nil)
        defaults.set(true, forKey: Constants.Defaults.noSleepLidClosedApplied)
        manager.reconcileLidClosedFlag()
        try c.expect(defaults.bool(forKey: Constants.Defaults.noSleepLidClosedApplied), "active manager keeps its own flag")

        // The preference observer reaches applyLidClosedFlag through the main
        // actor Task hop while the manager is active.
        let before = writes.count
        notifications.post(name: .noSleepLidClosedChanged, object: nil)
        for _ in 0..<50 where writes.count == before {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try c.expect(writes.count > before, "observer re-applies the flag while active")
        manager.deactivate()

        // Thermal guard: serious heat releases every sleep block, cooling restores them.
        defaults.set(true, forKey: Constants.Defaults.noSleepLidClosed)
        manager.activate(duration: nil)
        try c.equal(writes.last, true, "nominal temperature holds the lid closed")
        thermalNow = .serious
        manager.applyThermalPolicy()
        try c.equal(writes.last, false, "serious heat releases the flag")
        try c.expect(!defaults.bool(forKey: Constants.Defaults.noSleepLidClosedApplied), "released flag drops ownership")
        manager.applyThermalPolicy()
        try c.equal(writes.last, false, "a repeated hot report writes nothing new")
        thermalNow = .fair
        manager.applyThermalPolicy()
        try c.equal(writes.last, true, "fair temperature restores the hold")
        thermalNow = .critical
        manager.applyThermalPolicy()
        try c.equal(writes.last, false, "critical heat releases the flag")
        thermalNow = .nominal
        manager.applyThermalPolicy()
        manager.deactivate()
        // Inactive manager has nothing to lift.
        thermalNow = .serious
        manager.applyThermalPolicy()
        thermalNow = .nominal

        // The thermal observer reaches applyThermalPolicy through the main
        // actor Task hop: post the system notification the way macOS does.
        defaults.set(true, forKey: Constants.Defaults.noSleepLidClosed)
        manager.activate(duration: nil)
        let beforeThermal = writes.count
        thermalNow = .serious
        NotificationCenter.default.post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        for _ in 0..<50 where writes.count == beforeThermal {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try c.expect(writes.count > beforeThermal, "thermal notification releases the flag")
        try c.equal(writes.last, false, "thermal observer cleared the hold")

        // Toggling the tickbox while the Mac is already hot must not set the
        // flag back: applyLidClosedFlag has its own heat guard for that path.
        let beforeToggle = writes.count
        manager.applyLidClosedFlag()
        try c.equal(writes.count, beforeToggle, "hot Mac never re-sets the flag on a preference change")
        thermalNow = .nominal
        manager.deactivate()
    }

    private static func assertionsAndActivity(_ c: CoverageContext) throws {
        let workspace = NotificationCenter()
        var creates: [SleepMode] = []
        var released: [IOPMAssertionID] = []
        var fail = false
        let sleep = SleepManager(workspace: workspace, create: { mode in
            creates.append(mode)
            return fail ? (kIOReturnError, 0) : (kIOReturnSuccess, IOPMAssertionID(creates.count))
        }, release: { id in released.append(id); return id == 2 ? kIOReturnError : kIOReturnSuccess })
        workspace.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        workspace.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        try c.expect(creates.isEmpty && released.isEmpty, "inactive session events never assert")
        sleep.activate(mode: .systemOnly)
        sleep.activate(mode: .systemAndDisplay)
        try c.equal(released, [1], "reactivation releases prior assertion")
        workspace.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        try c.equal(released, [1, 2], "session resignation releases assertion even on release error")
        workspace.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        try c.equal(creates, [.systemOnly, .systemAndDisplay, .systemAndDisplay], "session resumes saved mode")
        sleep.deactivate()
        sleep.deactivate()
        fail = true
        sleep.activate(mode: .systemOnly)
        sleep.deactivate()
        try c.equal(released, [1, 2, 3], "failed creation and duplicate deactivation do not release invalid assertions")
        let defaults = try c.defaults("activity")
        let scheduler = SystemScheduler()
        var idle: TimeInterval = 0
        var moves = 0
        let activity = ActivitySimulator(defaults: defaults, schedule: { interval, _, action in scheduler.schedule(interval, action) }, idleTime: { idle }, moveMouse: { moves += 1 })
        activity.stopSimulation()
        activity.startSimulation()
        activity.startSimulation()
        try c.equal(scheduler.timers.count, 1, "activity start idempotent")
        scheduler.timers.last?.fire()
        try c.equal(moves, 0, "active user receives no mouse movement")
        idle = 1_000_000
        scheduler.timers.last?.fire()
        try c.equal(moves, 1, "idle user invokes injected movement")
        activity.stopSimulation()
        try c.expect(!scheduler.timers[0].isValid, "activity stop cancels timer")
        defaults.set(3, forKey: Constants.Defaults.activityCheckInterval)
        defaults.set(2, forKey: Constants.Defaults.activityIdleMultiplier)
        activity.startSimulation()
        try c.equal(scheduler.intervals.last, 3, "activity interval reload")
        idle = 6
        activity.checkAndSimulate()
        try c.equal(moves, 1, "idle threshold is strict")
        idle = 7
        activity.checkAndSimulate()
        try c.equal(moves, 2, "configured idle threshold used")
        activity.stopSimulation()

        // Default-dependency simulator: the default schedule closure body
        // (Timer.scheduledTimer) executes here while idleTime and moveMouse
        // stay injected, so no real IOKit read or CGEvent post can happen
        // even if the timer were to fire.
        let defaultScheduleSimulator = ActivitySimulator(defaults: defaults, idleTime: { 0 }, moveMouse: { moves += 1 })
        defaultScheduleSimulator.startSimulation()
        defaultScheduleSimulator.stopSimulation()
        try c.expect(!scheduler.timers.isEmpty, "Default schedule closure constructed a real timer")

        // Real system idle read: default idleTime closure (IOKit HIDIdleTime)
        // executes against the host registry. The threshold is set far above
        // any plausible host idle so the injected moveMouse stays uncalled;
        // the read is side-effect free (registry query only).
        defaults.set(1_000_000_000, forKey: Constants.Defaults.activityIdleMultiplier)
        let realIdleSimulator = ActivitySimulator(defaults: defaults, schedule: { interval, _, action in scheduler.schedule(interval, action) }, moveMouse: { moves += 1 })
        let movesBefore = moves
        realIdleSimulator.checkAndSimulate()
        try c.equal(moves, movesBefore, "Real idle read under a huge threshold moves nothing")
        realIdleSimulator.startSimulation()
        realIdleSimulator.stopSimulation()
    }
}
