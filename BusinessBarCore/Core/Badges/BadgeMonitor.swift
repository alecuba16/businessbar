import ApplicationServices
import AppKit
import Foundation
import os.log

// MARK: - BadgeMonitor
// Reads dock-icon badge labels via the Accessibility API.
// Uses a 1-second polling timer AND an AXObserver that fires when Dock child
// elements are created or destroyed (app launches / quits), keeping element
// references fresh without needing a restart.
//
// Internal — only BadgeManager should create and drive this type.

final class BadgeMonitor: BadgeMonitoring {
    // MARK: - Internal

    var onBadgeUpdate: ((String, BadgeValue?) -> Void)?

    private static let logger = Logger(subsystem: "com.businessbar.app", category: "BadgeMonitor")

    // MARK: - Private state

    private var pollTimer: Timer?
    private var dockPID: pid_t = 0
    private var dockElement: AXUIElement?
    private var appElements: [String: AXUIElement] = [:]

    // AXObserver for app launch / quit in the Dock
    private var axObserver: AXObserver?

    /// Last badge value reported per app — used to suppress duplicate poll logs.
    private var lastLoggedBadges: [String: BadgeValue?] = [:]

    // MARK: - Lifecycle

    private let defaults: UserDefaults
    private let trust: () -> Bool
    private let attribute: (AXUIElement, String) -> CFTypeRef?
    private let schedule: (TimeInterval, @escaping () -> Void) -> Timer
    private let observe: ((pid_t, AXUIElement, @escaping () -> Void) -> (() -> Void))?
    private var cancelObserver: (() -> Void)?
    private let resolveDock: () -> (pid_t, AXUIElement?)

    init(defaults: UserDefaults = .standard,
         trust: @escaping () -> Bool = { AXIsProcessTrusted() },
         dock: @escaping () -> (pid_t, AXUIElement?) = {
             guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.dock" }) else { return (0, nil) }
             return (app.processIdentifier, AXUIElementCreateApplication(app.processIdentifier))
         },
         attribute: @escaping (AXUIElement, String) -> CFTypeRef? = { element, name in
             var value: CFTypeRef?
             guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
             return value
         },
         schedule: @escaping (TimeInterval, @escaping () -> Void) -> Timer = { interval, action in
             Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { _ in action() }
         },
         observe: ((pid_t, AXUIElement, @escaping () -> Void) -> (() -> Void))? = nil) {
        self.defaults = defaults
        self.trust = trust
        self.attribute = attribute
        self.schedule = schedule
        self.observe = observe
        self.resolveDock = dock
        (dockPID, dockElement) = dock()
    }

    deinit {
        stopMonitoring()
    }

    // MARK: - API

    func startMonitoring(apps: [MonitoredApp]) {
        guard checkAccessibilityPermission() else {
            Self.logger.warning("startMonitoring — blocked: accessibility permission not granted")
            return
        }
        // The cached element predates the AX grant in this process or points
        // at a restarted Dock; a fresh resolve keeps later reads valid.
        resolveDockElement()
        Self.logger.info("startMonitoring — \(apps.count) app(s): \(apps.map { $0.bundleIdentifier })")
        updateAppElements(for: apps)
        startPollTimer()
        setupAXObserver()
    }

    func stopMonitoring() {
        Self.logger.info("stopMonitoring")
        stopPollTimer()
        tearDownAXObserver()
        appElements.removeAll()
        lastLoggedBadges.removeAll()
    }

    func updateAppElements(for apps: [MonitoredApp]) {
        appElements.removeAll()
        let allItems = allDockItemElements()
        if allItems.isEmpty, checkAccessibilityPermission() {
            // Reads can fail on a stale element while the process is still
            // trusted; retry once against a fresh Dock element.
            resolveDockElement()
            appElements = matchElements(allDockItemElements(), apps: apps)
        } else {
            appElements = matchElements(allItems, apps: apps)
        }
        let missed = apps.filter { self.appElements[$0.bundleIdentifier] == nil }.map { $0.bundleIdentifier }
        Self.logger.debug("updateAppElements — \(allItems.count) Dock item(s) scanned, \(self.appElements.count)/\(apps.count) app(s) matched: \(Array(self.appElements.keys))")
        if !missed.isEmpty {
            Self.logger.warning("updateAppElements — not found in Dock: \(missed)")
        }
    }

    private func matchElements(_ items: [AXUIElement], apps: [MonitoredApp]) -> [String: AXUIElement] {
        var matched: [String: AXUIElement] = [:]
        for element in items {
            if let bundleID = getBundleIdentifier(from: element),
               apps.contains(where: { $0.bundleIdentifier == bundleID }) {
                matched[bundleID] = element
            }
        }
        return matched
    }

    /// Returns every AXUIElement in the Dock that represents an individual app icon.
    ///
    /// On macOS 14+ the Dock accessibility tree is two levels deep:
    ///   Application (Dock) → AXList/AXGroup → AXDockItem
    ///
    /// On older versions the items may be direct children of the Application element.
    /// We handle both by checking for a bundle identifier at each level and descending
    /// one level further when the immediate child is a container (no bundle ID).
    func allDockItemElements() -> [AXUIElement] {
        guard let dockElement else {
            Self.logger.warning("allDockItemElements — dockElement is nil (Dock not set up)")
            return []
        }

        guard let topChildren = attribute(dockElement, kAXChildrenAttribute) as? [AXUIElement] else {
            Self.logger.warning("allDockItemElements — failed to read Dock children (AX permission revoked?)")
            return []
        }

        var items: [AXUIElement] = []
        for child in topChildren {
            if getBundleIdentifier(from: child) != nil {
                items.append(child)
            } else {
                if let grandchildren = attribute(child, kAXChildrenAttribute) as? [AXUIElement] {
                    items.append(contentsOf: grandchildren)
                }
            }
        }
        let bundleIDs = items.compactMap { getBundleIdentifier(from: $0) }
        Self.logger.debug("allDockItemElements — \(topChildren.count) top-level child(ren), \(items.count) dock item(s) found, bundle IDs: \(bundleIDs)")
        return items
    }

    // MARK: - Dock element setup

    /// Re-resolves the Dock application element. Called when monitoring
    /// starts and whenever reads fail: an element cached before the AX
    /// grant, or one whose Dock quit, keeps failing forever no matter how
    /// trusted the process is.
    private func resolveDockElement() {
        let (pid, element) = resolveDock()
        dockPID = pid
        dockElement = element
        if pid == 0 {
            Self.logger.warning("resolveDockElement — Dock not found among running applications")
        }
    }

    func restartPollTimer() {
        guard pollTimer != nil else { return }
        startPollTimer()
    }

    // MARK: - Poll timer

    private var currentPollInterval: TimeInterval {
        let stored = defaults.integer(forKey: Constants.Defaults.badgePollInterval)
        return TimeInterval(stored > 0 ? stored : Constants.DefaultValues.badgePollInterval)
    }

    private func startPollTimer() {
        stopPollTimer()
        let interval = currentPollInterval
        pollTimer = schedule(interval) { [weak self] in
            self?.pollBadges()
        }
    }

    private func stopPollTimer() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    func pollBadges() {
        healStaleDockElement()
        for (bundleID, element) in appElements {
            let badge = getBadgeValue(from: element)
            // Flatten BadgeValue?? to BadgeValue?: a missing entry must read
            // as nil, not .some(nil), or the first badge-less poll delivers
            // a spurious clear.
            let previous = lastLoggedBadges[bundleID] ?? nil
            guard badge != previous else { continue }
            Self.logger.debug("poll — \(bundleID): \(previous.map { String(describing: $0) } ?? "none") → \(String(describing: badge))")
            lastLoggedBadges[bundleID] = badge
            onBadgeUpdate?(bundleID, badge)
        }
    }

    /// A dead Dock element (Dock restart, or the element predating the AX
    /// grant) reads as nil for every attribute, which pollBadges cannot
    /// tell apart from a badge-less app. Probing the Dock's own children
    /// separates the two: a failed probe means the element itself is
    /// unreadable, so re-resolve, re-match and re-arm the observer before
    /// this poll reports spurious clears.
    private func healStaleDockElement() {
        guard !appElements.isEmpty, checkAccessibilityPermission(), let dockElement else { return }
        guard attribute(dockElement, kAXChildrenAttribute) == nil else { return }
        Self.logger.warning("poll — Dock element unreadable while trusted; re-resolving")
        resolveDockElement()
        refreshDockChildren()
        // The observer watches the resolved pid's element; a Dock restart
        // changed the pid, so re-arm or launch/quit detection stays dead.
        setupAXObserver()
    }

    // MARK: - AXObserver (app launch / quit detection)

    private func setupAXObserver() {
        if let observe, let dockElement {
            cancelObserver?()
            cancelObserver = observe(dockPID, dockElement) { [weak self] in self?.refreshDockChildren() }
            return
        }
        guard dockPID != 0 else {
            Self.logger.warning("setupAXObserver — skipped (dockPID is 0)")
            return
        }
        tearDownAXObserver()

        var observer: AXObserver?
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        let result = AXObserverCreate(dockPID, { _, element, notification, refcon in
            guard let refcon else { return }
            let monitor = Unmanaged<BadgeMonitor>.fromOpaque(refcon).takeUnretainedValue()
            monitor.handleDockChildChange(element: element, notification: notification as String)
        }, &observer)

        guard result == .success, let observer else {
            Self.logger.error("setupAXObserver — AXObserverCreate failed (error \(result.rawValue))")
            return
        }

        axObserver = observer

        guard let dockElement else {
            // AXObserverCreate can succeed for a pid whose Dock element was
            // never resolved; adding notifications needs the element.
            Self.logger.warning("setupAXObserver — observer created without a dock element")
            axObserver = nil
            return
        }

        AXObserverAddNotification(observer, dockElement, kAXCreatedNotification as CFString, selfPtr)
        AXObserverAddNotification(observer, dockElement, kAXUIElementDestroyedNotification as CFString, selfPtr)

        CFRunLoopAddSource(
            CFRunLoopGetMain(),
            AXObserverGetRunLoopSource(observer),
            .defaultMode
        )
        Self.logger.info("setupAXObserver — watching kAXCreated + kAXUIElementDestroyed on Dock")
    }

    private func tearDownAXObserver() {
        cancelObserver?()
        cancelObserver = nil
        guard let observer = axObserver, let dockElement else {
            axObserver = nil
            return
        }
        AXObserverRemoveNotification(observer, dockElement, kAXCreatedNotification as CFString)
        AXObserverRemoveNotification(observer, dockElement, kAXUIElementDestroyedNotification as CFString)
        CFRunLoopRemoveSource(
            CFRunLoopGetMain(),
            AXObserverGetRunLoopSource(observer),
            .defaultMode
        )
        axObserver = nil
    }

    private func handleDockChildChange(element: AXUIElement, notification: String) {
        Self.logger.debug("handleDockChildChange — notification: \(notification)")
        refreshDockChildren()
    }

    func refreshDockChildren() {
        let currentBundleIDs = Set(appElements.keys)
        var freshElements: [String: AXUIElement] = [:]

        for item in allDockItemElements() {
            guard let bundleID = getBundleIdentifier(from: item) else { continue }
            if currentBundleIDs.contains(bundleID) {
                freshElements[bundleID] = item
            }
        }

        appElements = freshElements
        Self.logger.debug("handleDockChildChange — refreshed \(freshElements.count) element(s): \(Array(freshElements.keys))")
    }

    // MARK: - AX attribute helpers

    private func getBundleIdentifier(from element: AXUIElement) -> String? {
        // Approach 1: AXBundleIdentifier — present on some older macOS versions.
        if let bundleID = attribute(element, "AXBundleIdentifier") as? String, !bundleID.isEmpty {
            return bundleID
        }

        // Approach 2: AXURL → Bundle.bundleIdentifier — macOS 14+ Dock items
        // expose the app bundle as a file URL instead of a bare bundle-ID string.
        if let nsURL = attribute(element, "AXURL") as? NSURL {
            return Bundle(url: nsURL as URL)?.bundleIdentifier
        }

        return nil
    }

    private func getBadgeValue(from element: AXUIElement) -> BadgeValue? {
        return Self.parseBadge(attribute(element, "AXStatusLabel") as? String)
    }

    /// nil = no badge, .unknown = label with no digits (dot state),
    /// .known(n) = label with a real count. Digit overflow beyond Int clamps
    /// to .unknown rather than inventing a number.
    static func parseBadge(_ text: String?) -> BadgeValue? {
        guard let badgeText = text, !badgeText.isEmpty else { return nil }
        let digits = badgeText.prefix(while: { $0.isNumber })
        guard let count = Int(digits) else { return .unknown }
        return count > 0 ? .known(count) : nil
    }

    // MARK: - Permission

    private func checkAccessibilityPermission() -> Bool {
        trust()
    }

    /// Opens the Accessibility pane through the injectable seam; coverage
    /// fixtures replace it so the host never launches System Settings.
    static func requestAccessibilityPermission() {
        requestAccessibilityPane.map { $0() } ?? {
            NSWorkspace.shared.open(BadgeManager.accessibilityPaneURL)
        }()
    }

    nonisolated(unsafe) static var requestAccessibilityPane: (() -> Void)?
}
