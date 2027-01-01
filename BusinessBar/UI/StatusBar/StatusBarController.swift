import AppKit
import BusinessBarCore
import Combine
import KeyboardShortcuts
import os.log
import SwiftUI

@MainActor
protocol StatusItemBacking: AnyObject {
    var button: NSButton? { get }
    var menu: NSMenu? { get set }
    var length: CGFloat { get set }
}

@MainActor
private final class LiveStatusItemBacking: StatusItemBacking {
    let item: NSStatusItem
    init(length: CGFloat) { item = NSStatusBar.system.statusItem(withLength: length) }
    var button: NSButton? { item.button }
    var menu: NSMenu? {
        get { item.menu }
        set { item.menu = newValue }
    }
    var length: CGFloat {
        get { item.length }
        set { item.length = newValue }
    }
}

@MainActor
private final class BadgeToastPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class StatusBarController: NSObject {
    @MainActor
    struct Effects {
        var makeStatusItem: (CGFloat) -> any StatusItemBacking = { LiveStatusItemBacking(length: $0) }
        var removeStatusItem: (any StatusItemBacking) -> Void = {
            if let live = $0 as? LiveStatusItemBacking { NSStatusBar.system.removeStatusItem(live.item) }
        }
        var now: () -> Date = Date.init
        var scheduleTimer: (TimeInterval, @escaping (Timer) -> Void) -> Timer = {
            Timer.scheduledTimer(withTimeInterval: $0, repeats: true, block: $1)
        }
        var registerShortcut: (KeyboardShortcuts.Name, @escaping () -> Void) -> Void = { KeyboardShortcuts.onKeyUp(for: $0, action: $1) }
        var getShortcut: (KeyboardShortcuts.Name) -> KeyboardShortcuts.Shortcut? = { KeyboardShortcuts.getShortcut(for: $0) }
        var removeShortcutHandler: (KeyboardShortcuts.Name) -> Void = { KeyboardShortcuts.removeHandler(for: $0) }
        var setShortcut: (KeyboardShortcuts.Shortcut?, KeyboardShortcuts.Name) -> Void = { KeyboardShortcuts.setShortcut($0, for: $1) }
        var loadTemplates: () -> [PromptTemplate] = { TemplateStore().load() }
        var runningBundleIDs: () -> Set<String> = { Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)) }
        var resolveApplication: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
        var openApplication: (URL) -> Void = {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.openApplication(at: $0, configuration: configuration)
        }
        var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
        var togglePanel: () -> Void = { CompanionPanelController.shared.togglePanel(clientProvider: { CompanionConfigService.makeChatClient() }) }
        var makeClient: (UUID?) -> LLMClient? = { CompanionConfigService.makeClient(forModelID: $0) }
        var rewrite: (PromptTemplate, LLMClient) -> Void = { RewriteCoordinator.shared.startRewrite(template: $0, client: $1) }
        var toast: (String, String, TimeInterval) -> Void = { ToastCenter.shared.show($0, icon: $1, duration: $2) }
        var showToastPanel: (NSPanel, NSButton) -> Void = { panel, button in
            StatusBarController.positionToastPanel(panel, anchoredTo: button)
        }
        var closeToastPanel: (NSPanel) -> Void = { $0.orderOut(nil) }
        var scheduleDismiss: (DispatchWorkItem) -> Void = { DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: $0) }
        var answerInvite: (CalendarEvent, CalendarEvent.RSVPStatus) -> Void = { event, status in
            InviteResponder.shared.answer(event, status)
        }
        var openInviteInCalendar: (CalendarEvent) -> Void = { event in
            InviteCalendarOpener.open(event)
        }
        var quit: () -> Void = { NSApp.terminate(nil) }
    }

    private let effects: Effects
    private let defaults: UserDefaults
    private let notifications: NotificationCenter
    private var mainStatusItem: (any StatusItemBacking)?
    private var badgeStatusItems: [String: any StatusItemBacking] = [:]

    // MARK: - Toast
    /// Last-seen badge per app, as the persisted count form. nil = never seen
    /// (no toast on first read).
    private var previousBadgeCounts: [String: Int] = [:]
    /// The currently visible badge toast panel, if any.
    private var activeToastPanel: NSPanel?
    /// Pending auto-dismiss work item so it can be cancelled on new toasts.
    private var toastDismissTask: DispatchWorkItem?

    /// Refreshes the status bar text every 60 s so relative times stay accurate.
    private var minuteRefreshTimer: Timer?

    // MARK: - Icon caches

    /// Colored calendar icon matching the AppIcon's blue/purple brand color.
    /// Used when no meeting or NoSleep is active — gives the idle status bar
    /// item the same visual identity as the app icon.
    private lazy var cachedAppIcon: NSImage? = Self.renderBrandedIcon()
    private var cachedNoSleepInfiniteIcon: NSImage?
    private var cachedNoSleepTimedIcon: NSImage?
    /// Tracks the last-rendered badge image per app to avoid redundant CIFilter work.
    /// Includes the indicator scale so changing only the bubble size re-renders.
    private var renderedBadgeImages: [String: (badge: BadgeValue?, indicatorScale: CGFloat, grayscale: Bool, image: NSImage)] = [:]

    private let meetingManager: MeetingManager
    private let badgeManager: BadgeManager
    private let noSleepManager: NoSleepManager
    private let onShowPreferences: () -> Void

    private var cancellables = Set<AnyCancellable>()
    private var isCalendarFeatureEnabled: Bool {
        isFeatureEnabled(Constants.Defaults.featureCalendar)
    }
    private var isNoSleepFeatureEnabled: Bool {
        isFeatureEnabled(Constants.Defaults.featureNoSleep)
    }
    private var isBadgeFeatureEnabled: Bool {
        isFeatureEnabled(Constants.Defaults.featureBadges)
    }
    private var isCompanionFeatureEnabled: Bool {
        isFeatureEnabled(Constants.Defaults.featureCompanion)
    }
    private enum EventTimeMode: String {
        case relative
        case absolute
    }

    private static let absoluteTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private var currentEventTimeMode: EventTimeMode {
        let rawValue = defaults.string(forKey: Constants.Defaults.timeFormat)
        return EventTimeMode(rawValue: rawValue ?? EventTimeMode.relative.rawValue) ?? .relative
    }

    /// Hours threshold at which relative times round to whole hours.
    /// 0 = always show exact (e.g. "1h31m"), 1 = round when >1h, 2 = round when >2h, etc.
    private var currentRoundingThreshold: Int {
        let value = defaults.integer(forKey: Constants.Defaults.timeRoundingThreshold)
        return value >= 0 ? value : 0
    }

    private func isFeatureEnabled(_ key: String) -> Bool {
        if let value = defaults.object(forKey: key) as? Bool {
            return value
        }
        return true
    }

    /// Whether an app with no badge drops its color, the Grayscale toggle.
    private var grayscaleWhenIdle: Bool {
        isFeatureEnabled(Constants.Defaults.grayscaleWhenNoNotifications)
    }

    /// Width of each badge status item is derived from the selected icon size
    /// so the spacing stays consistent with the cropped icon.
    private var badgeIconDimension: CGFloat {
        let setting = defaults.string(forKey: Constants.Defaults.badgeIconSize) ?? "small"
        return setting == "medium" ? 18 : 14
    }

    /// Scale of the count bubble / dot overlaid on a badge icon, independent of
    /// the icon size: one preference drives the red circle diameter and the
    /// number font together.
    private var badgeIndicatorScale: CGFloat {
        let setting = defaults.string(forKey: Constants.Defaults.badgeIndicatorSize) ?? "medium"
        return setting == "small" ? 0.8 : (setting == "large" ? 1.4 : 1)
    }

    init(meetingManager: MeetingManager, badgeManager: BadgeManager, noSleepManager: NoSleepManager, defaults: UserDefaults = .standard, notifications: NotificationCenter = .default, effects: Effects? = nil, onShowPreferences: @escaping () -> Void) {
        self.defaults = defaults
        self.notifications = notifications
        self.effects = effects ?? Effects()
        self.meetingManager = meetingManager
        self.badgeManager = badgeManager
        self.noSleepManager = noSleepManager
        self.onShowPreferences = onShowPreferences

        super.init()

        setupMainStatusItem()
        setupObservers()
        setupKeyboardShortcuts()
        observeTemplateStore()
        syncTemplateShortcuts()
        startMinuteRefreshTimer()
    }

    private func setupMainStatusItem() {
        mainStatusItem = effects.makeStatusItem(NSStatusItem.variableLength)

        // Create a single persistent NSMenu whose contents are rebuilt by
        // NSMenuDelegate.menuWillOpen right before each display. This means the
        // menu always reads fully-committed property values (no @Published willSet
        // timing issues) and never needs to be proactively pushed from observers.
        let menu = NSMenu()
        menu.delegate = self
        mainStatusItem?.menu = menu

        updateMainStatusItem()
    }

    private func setupObservers() {
        // @Published fires in willSet — before the new value is stored on the property.
        // Reading the property inside a sink therefore returns the OLD value.
        // Wrapping in DispatchQueue.main.async defers the read to after willSet
        // completes so we always see the freshly committed value.

        meetingManager.$nextEvent
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.updateMainStatusItem() }
            }
            .store(in: &cancellables)

        meetingManager.$pendingRSVPEvents
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.updateMainStatusItem() }
            }
            .store(in: &cancellables)

        meetingManager.$timeChangedEvents
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.updateMainStatusItem() }
            }
            .store(in: &cancellables)

        meetingManager.$isLoading
            .filter { !$0 }
            .sink { [weak self] _ in
                // Also refresh the icon when loading finishes — $nextEvent may not
                // fire if nextEvent was already nil before and after the refresh.
                DispatchQueue.main.async { self?.updateMainStatusItem() }
            }
            .store(in: &cancellables)

        noSleepManager.$isActive
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.updateMainStatusItem() }
            }
            .store(in: &cancellables)

        // Wrap in DispatchQueue.main.async so we read badgeManager's properties
        // AFTER @Published's willSet has committed the new value.
        badgeManager.$badges
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.updateBadgeStatusItems() }
            }
            .store(in: &cancellables)

        // Adding or removing a monitored app must also refresh the status items —
        // the badges dict won't fire when only the app list changes.
        badgeManager.$monitoredApps
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.updateBadgeStatusItems() }
            }
            .store(in: &cancellables)

        notifications.publisher(for: .businessBarPreferencesDidChange)
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    self?.startMinuteRefreshTimer() // restarts/stops based on feature flag
                    self?.updateMainStatusItem()
                    self?.updateBadgeStatusItems()
                    if let menu = self?.mainStatusItem?.menu {
                        self?.menuWillOpen(menu)
                    }
                }
            }
            .store(in: &cancellables)
    }

    /// Coverage hook: materializes the persistent menu (which normally
    /// fills only on menuWillOpen) and hands it back for assertions.
    var mainMenuForCoverage: NSMenu? {
        guard let menu = mainStatusItem?.menu else { return nil }
        menuWillOpen(menu)
        return menu
    }

    /// Coverage hook: drives the missing-symbol fallback of the changed-
    /// times icon. SF Symbols ship with the OS, so the production path can
    /// never miss; the hook passes a nonexistent name to reach the branch.
    func timeChangedIconFallbackForCoverage() -> NSImage? {
        makeTimeChangedIcon(count: 1, symbolName: "businessbar.nonexistent.symbol")
    }

    /// Coverage hook: the branded idle icon instance, so scenarios can
    /// assert the missing-symbol fallback returns the same image.
    var cachedAppIconForCoverage: NSImage? { cachedAppIcon }

    /// Coverage hook: drives the missing-symbol fallback of the pending-RSVP
    /// icon, mirroring timeChangedIconFallbackForCoverage.
    func pendingRSVPIconFallbackForCoverage() -> NSImage? {
        makePendingRSVPIcon(count: 1, symbolName: "businessbar.nonexistent.symbol")
    }

    /// Coverage hook: the NoSleep remaining-time string, so scenarios can
    /// exercise both the infinite and the scheduled-duration branches.
    var noSleepTimeDescriptionForCoverage: String { noSleepTimeDescription }

    // MARK: - Minute refresh timer (power-efficient)

    /// Starts the 60-second refresh timer only when the calendar feature is
    /// enabled.  When the feature is off the timer is a waste of CPU cycles
    /// since there is no event text to keep up-to-date.
    private func startMinuteRefreshTimer() {
        stopMinuteRefreshTimer()
        guard isCalendarFeatureEnabled else { return }
        minuteRefreshTimer = effects.scheduleTimer(60) { [weak self] _ in
            DispatchQueue.main.async {
                self?.meetingManager.recalculateNextEvent()
                self?.updateMainStatusItem()
            }
        }
    }

    private func stopMinuteRefreshTimer() {
        minuteRefreshTimer?.invalidate()
        minuteRefreshTimer = nil
    }

    private func updateMainStatusItem() {
        guard let button = mainStatusItem?.button else { return }

        // Always start from a clean slate so stale state from a previous branch
        // never bleeds through into the new layout.
        button.image = nil
        button.imagePosition = .imageLeft
        button.attributedTitle = NSAttributedString()
        button.contentTintColor = nil

        let nextEventToShow = isCalendarFeatureEnabled ? meetingManager.nextEvent : nil
        let shouldShowNoSleep = noSleepManager.isActive && isNoSleepFeatureEnabled
        let pendingRSVPCount = isCalendarFeatureEnabled ? meetingManager.pendingRSVPEvents.count : 0
        let timeChangedCount = isCalendarFeatureEnabled ? meetingManager.timeChangedEvents.count : 0

        // ── Display logic ──────────────────────────────────────────────
        //
        //  Meeting only    → text only ("Team Standup in 12m"), no icon
        //  NoSleep only    → coffee cup icon with ∞ or clock badge
        //  Both active     → meeting text + NoSleep cup icon (imageRight)
        //  Idle (nothing)  → branded calendar icon (same color as AppIcon)
        //

        if shouldShowNoSleep {
            // NoSleep icon: ☕∞ for infinite, ☕🕐 for scheduled
            button.image = makeNoSleepStatusImage()

            if let nextEvent = nextEventToShow {
                // NoSleep + meeting: meeting text with cup icon on the right
                button.imagePosition = .imageRight
                button.attributedTitle = makeMeetingAttributedString(
                    for: nextEvent,
                    pendingRSVPCount: pendingRSVPCount,
                    timeChangedCount: timeChangedCount
                )
            } else {
                // NoSleep only: just the cup icon, no text
                button.imagePosition = .imageOnly
            }
        } else if let nextEvent = nextEventToShow {
            // Meeting only: text, no icon
            button.imagePosition = .noImage
            button.attributedTitle = makeMeetingAttributedString(
                for: nextEvent,
                pendingRSVPCount: pendingRSVPCount,
                timeChangedCount: timeChangedCount
            )
        } else if timeChangedCount > 0 {
            // Idle but times moved: calendar icon with an orange exclamation badge
            button.image = makeTimeChangedIcon(count: timeChangedCount)
            button.imagePosition = .imageOnly
        } else if pendingRSVPCount > 0 {
            // Idle but invitations wait: calendar icon with a question badge
            button.image = makePendingRSVPIcon(count: pendingRSVPCount)
            button.imagePosition = .imageOnly
        } else {
            // Idle: branded calendar icon matching the AppIcon's style
            button.image = cachedAppIcon
            button.imagePosition = .imageOnly
        }
    }

    // MARK: - Status bar image/title helpers

    /// Composite icon for the NoSleep status bar item.
    ///
    ///   ☕∞  — infinite NoSleep (cup + infinity symbol)
    ///   ☕🕐 — scheduled NoSleep (cup + clock symbol)
    ///
    /// The cup is rendered in white with a small badge overlay indicating
    /// the mode. `isTemplate = false` ensures AppKit never silhouettes the
    /// glyphs, so the icon is always visible in both light and dark menu bars.
    private func makeNoSleepStatusImage() -> NSImage {
        let isInfinite = noSleepManager.timeRemaining.isInfinite

        if isInfinite, let cached = cachedNoSleepInfiniteIcon { return cached }
        if !isInfinite, let cached = cachedNoSleepTimedIcon { return cached }

        let modeSymbol = isInfinite ? "infinity" : "clock"

        // Layout: cup (16pt) + gap (2pt) + badge (10pt)
        let cupSize:   CGFloat = 16
        let badgeSize: CGFloat = 10
        let gap:       CGFloat = 2
        let totalW:    CGFloat = cupSize + gap + badgeSize
        let totalH:    CGFloat = 18

        let result = NSImage(size: NSSize(width: totalW, height: totalH),
                             flipped: false) { _ in
            let white = NSImage.SymbolConfiguration(paletteColors: [.white])

            // Draw the coffee cup
            let cupConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
                .applying(white)
            if let cup = NSImage(systemSymbolName: "cup.and.heat.waves",
                                 accessibilityDescription: nil)?
                .withSymbolConfiguration(cupConfig) {
                cup.isTemplate = false
                let y = (totalH - cupSize) / 2
                cup.draw(in: NSRect(x: 0, y: y, width: cupSize, height: cupSize))
            }

            // Draw the mode badge (∞ or 🕐)
            let badgeConfig = NSImage.SymbolConfiguration(pointSize: 9, weight: .medium)
                .applying(white)
            if let badge = NSImage(systemSymbolName: modeSymbol,
                                   accessibilityDescription: nil)?
                .withSymbolConfiguration(badgeConfig) {
                badge.isTemplate = false
                let y = (totalH - badgeSize) / 2
                badge.draw(in: NSRect(x: cupSize + gap, y: y, width: badgeSize, height: badgeSize))
            }

            return true
        }
        result.isTemplate = false

        if isInfinite { cachedNoSleepInfiniteIcon = result }
        else { cachedNoSleepTimedIcon = result }
        return result
    }


    /// Renders the calendar.badge.clock SF Symbol in the app's brand color
    /// (blue/purple matching the AppIcon) as a non-template image.
    ///
    /// This is the idle icon — shown when no meeting or NoSleep is active.
    /// Using the brand color instead of a template image makes the status bar
    /// icon visually consistent with the app icon in Finder/Launchpad.
    private static func renderBrandedIcon() -> NSImage? {
        // Brand color matching the AppIcon's blue/purple (RGB ~70, 80, 170).
        let brandColor = NSColor(red: 70/255, green: 80/255, blue: 170/255, alpha: 1.0)
        let white = NSColor.white

        let iconSize = NSSize(width: 20, height: 20)

        let icon = NSImage(size: iconSize, flipped: false) { rect in
            NSColor.clear.setFill()
            rect.fill()

            // Render the calendar.badge.clock symbol using palette colors
            // so the main body is the brand color and the badge is white.
            let paletteConfig = NSImage.SymbolConfiguration(
                paletteColors: [brandColor, white]
            )
            let sizeConfig = NSImage.SymbolConfiguration(
                pointSize: 16, weight: .medium
            )
            let config = paletteConfig.applying(sizeConfig)

            guard let symbol = NSImage(
                systemSymbolName: "calendar.badge.clock",
                accessibilityDescription: "BusinessBar"
            )?.withSymbolConfiguration(config) else { return false }

            symbol.isTemplate = false
            let symbolSize = symbol.size
            let origin = NSPoint(
                x: (rect.width - symbolSize.width) / 2,
                y: (rect.height - symbolSize.height) / 2
            )
            symbol.draw(in: NSRect(origin: origin, size: symbolSize))

            return true
        }
        icon.isTemplate = false
        return icon
    }

    /// Branded calendar icon with a red question badge in the corner when
    /// invitations are waiting. Reuses the SF Symbol's own badge variant so
    /// the geometry stays consistent with the idle icon.
    private func makePendingRSVPIcon(count: Int, symbolName: String = "calendar.badge.exclamationmark") -> NSImage? {
        let brandColor = NSColor(red: 70/255, green: 80/255, blue: 170/255, alpha: 1.0)
        let white = NSColor.white
        let red = NSColor.systemRed

        let paletteConfig = NSImage.SymbolConfiguration(paletteColors: [brandColor, white, red])
        let sizeConfig = NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)
        let config = paletteConfig.applying(sizeConfig)

        guard let symbol = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: "\(count) invitations waiting"
        )?.withSymbolConfiguration(config) else {
            return cachedAppIcon
        }
        symbol.isTemplate = false
        return symbol
    }

    /// Branded calendar icon with an orange exclamation badge when seen
    /// events moved their times. Mirrors the pending badge geometry so both
    /// idle states read consistently.
    private func makeTimeChangedIcon(count: Int, symbolName: String = "calendar.badge.exclamationmark") -> NSImage? {
        let brandColor = NSColor(red: 70/255, green: 80/255, blue: 170/255, alpha: 1.0)
        let white = NSColor.white
        let orange = NSColor.systemOrange

        let paletteConfig = NSImage.SymbolConfiguration(paletteColors: [brandColor, white, orange])
        let sizeConfig = NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)
        let config = paletteConfig.applying(sizeConfig)

        guard let symbol = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: "\(count) events changed time"
        )?.withSymbolConfiguration(config) else {
            return cachedAppIcon
        }
        symbol.isTemplate = false
        return symbol
    }

    /// NoSleep remaining time as a compact string for tooltip or accessibility.
    /// Returns "∞" for infinite or "1h 23m" / "45m" for scheduled durations.
    private var noSleepTimeDescription: String {
        if noSleepManager.timeRemaining.isInfinite {
            return "∞"
        }
        let totalSeconds = Int(noSleepManager.timeRemaining)
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        } else {
            return "\(minutes)m"
        }
    }

    /// Truncated meeting title + countdown/remaining-time string.
    private func makeMeetingAttributedString(
        for event: CalendarEvent,
        pendingRSVPCount: Int = 0,
        timeChangedCount: Int = 0
    ) -> NSAttributedString {
        let titleMaxLength = defaults.integer(forKey: Constants.Defaults.meetingTitleMaxLength)
        let maxLength = titleMaxLength > 0 ? titleMaxLength : Constants.DefaultValues.meetingTitleMaxLength
        let title = event.title.truncated(to: maxLength)
        let timeString = formatEventTime(event)
        let string = NSMutableAttributedString(string: "\(title) \(timeString)  ")
        if pendingRSVPCount > 0 {
            string.append(Self.pendingRSVPBadge(count: pendingRSVPCount))
        }
        if timeChangedCount > 0 {
            string.append(Self.timeChangedBadge(count: timeChangedCount))
        }
        return string
    }

    /// Red "N?" segment appended to the meeting text when invitations are
    /// unanswered. Menu bar text has no semantic color roles, so the red
    /// tint is a deliberate choice over a neutral label color.
    private static func pendingRSVPBadge(count: Int) -> NSAttributedString {
        let text = count == 1 ? " 1?" : " \(count)?"
        let badge = NSMutableAttributedString(string: text)
        badge.addAttribute(.foregroundColor, value: NSColor.systemRed, range: NSRange(location: 0, length: text.count))
        badge.addAttribute(.font, value: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium), range: NSRange(location: 0, length: text.count))
        return badge
    }

    /// Orange "N!" segment appended to the meeting text when seen events
    /// moved their times. Same monospaced-digit treatment as the pending
    /// badge; orange marks a change rather than red marking a question.
    private static func timeChangedBadge(count: Int) -> NSAttributedString {
        let text = count == 1 ? " 1!" : " \(count)!"
        let badge = NSMutableAttributedString(string: text)
        badge.addAttribute(.foregroundColor, value: NSColor.systemOrange, range: NSRange(location: 0, length: text.count))
        badge.addAttribute(.font, value: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium), range: NSRange(location: 0, length: text.count))
        return badge
    }

    private func formatEventTime(_ event: CalendarEvent) -> String {
        switch currentEventTimeMode {
        case .relative:
            let now = effects.now()

            if event.isHappening {
                let minutes = Int(event.endDate.timeIntervalSince(now) / 60)
                return "(ends \(formatRelative(minutes: minutes)))"
            } else {
                let minutes = Int(event.startDate.timeIntervalSince(now) / 60)
                return "in \(formatRelative(minutes: minutes))"
            }

        case .absolute:
            let fmt = Self.absoluteTimeFormatter
            let start = fmt.string(from: event.startDate)
            let end = fmt.string(from: event.endDate)
            return "(\(start)-\(end))"
        }
    }

    /// Formats a minute count into a compact relative string.
    /// - Parameter minutes: total minutes (positive)
    /// - Returns: e.g. "5m", "1h", "1h31m", "2h"
    private func formatRelative(minutes: Int) -> String {
        let threshold = currentRoundingThreshold

        if threshold > 0 && minutes >= threshold * 60 {
            return "\(Int(round(Double(minutes) / 60.0)))h"
        } else if minutes < 60 {
            return "\(minutes)m"
        } else {
            let hours = minutes / 60
            let mins = minutes % 60
            return mins == 0 ? "\(hours)h" : "\(hours)h\(mins)m"
        }
    }

    private func updateBadgeStatusItems() {
        guard isBadgeFeatureEnabled else {
            for item in badgeStatusItems.values {
                effects.removeStatusItem(item)
            }
            badgeStatusItems.removeAll()
            previousBadgeCounts.removeAll()
            return
        }

        let monitoredApps = badgeManager.monitoredApps
        let badges        = badgeManager.badges

        let hideWhenNotRunning     = defaults.bool(forKey: Constants.Defaults.hideIconWhenNotRunning)
        let hideWhenNoNotification = defaults.bool(forKey: Constants.Defaults.hideIconWhenNoNotification)
        let iconSize = badgeIconDimension
        let indicatorScale = badgeIndicatorScale

        // Only query running apps when the preference that needs it is enabled.
        let runningBundleIDs: Set<String> = hideWhenNotRunning
            ? effects.runningBundleIDs()
            : []

        // Ensure a status item exists for every monitored app.
        let monitoredBundleIDs = Set(monitoredApps.map { $0.bundleIdentifier })
        let currentBundleIDs   = Set(badgeStatusItems.keys)

        // Remove status items for apps no longer in the monitored list.
        for bundleID in currentBundleIDs.subtracting(monitoredBundleIDs) {
            if let item = badgeStatusItems[bundleID] {
                effects.removeStatusItem(item)
                badgeStatusItems.removeValue(forKey: bundleID)
                renderedBadgeImages.removeValue(forKey: bundleID)
            }
        }

        // A zero-length NSStatusItem still renders its button's ~2px padding,
        // so hidden items are fully removed instead of collapsed via `length = 0`.
        var bundleIDsToHide: Set<String> = []
        for app in monitoredApps {
            let bundleID = app.bundleIdentifier

            let badge = badges[bundleID]
            let badgeKey = badge.persistedCount
            let isRunning = runningBundleIDs.contains(bundleID)

            // Toast: show when the badge increases after the first observed
            // read. nil previousBadgeCounts entry means the app was just
            // added — record the baseline without toasting so we don't fire
            // on pre-existing unread counts. Rank: none < unknown < known,
            // so a dot appearing from nothing toasts, but any real count
            // outranks the dot and a higher known count still beats lower.
            let previousKey = previousBadgeCounts[bundleID]
            previousBadgeCounts[bundleID] = badgeKey
            let increased = badgeRank(badgeKey) > badgeRank(previousKey ?? 0) && badgeKey != 0
            if increased,
               badgeStatusItems[bundleID] != nil {
                if let button = badgeStatusItems[bundleID]?.button {
                    showToast(for: app, badge: badge, anchoredTo: button)
                }
            }

            // Hide when there are no notifications (badge nil) and the relevant
            // preference is on. "No notification" supersedes "not running" since it
            // is the broader condition.
            let shouldHide = badge == nil && (hideWhenNoNotification || (hideWhenNotRunning && !isRunning))
            if shouldHide {
                bundleIDsToHide.insert(bundleID)
            }
        }

        // Remove items whose app must stay hidden (recreated when it becomes visible).
        for bundleID in bundleIDsToHide {
            if let item = badgeStatusItems[bundleID] {
                effects.removeStatusItem(item)
                badgeStatusItems.removeValue(forKey: bundleID)
            }
            renderedBadgeImages.removeValue(forKey: bundleID)
        }

        // Add status items for newly monitored apps and for apps that became visible again.
        for app in monitoredApps {
            let bundleID = app.bundleIdentifier
            guard !bundleIDsToHide.contains(bundleID), badgeStatusItems[bundleID] == nil else { continue }
            let item = effects.makeStatusItem(iconSize)
            badgeStatusItems[bundleID] = item
            if let button = item.button {
                button.target = self
                button.action = #selector(badgeStatusItemClicked(_:))
            }
        }

        for app in monitoredApps {
            let bundleID = app.bundleIdentifier
            guard let item = badgeStatusItems[bundleID],
                  let button = item.button else { continue }

            item.length = iconSize

            guard let icon = app.icon else { continue }

            let badge = badges[bundleID]
            let grayscale = badge == nil && grayscaleWhenIdle
            let cached = renderedBadgeImages[bundleID]
            if cached?.badge == badge, cached?.indicatorScale == indicatorScale, cached?.grayscale == grayscale, button.image != nil {
                continue
            }

            let iconRect = NSSize(width: iconSize, height: iconSize)
            let newImage: NSImage
            switch badge {
            case .some(.known(let count)):
                newImage = resized(icon, to: iconRect).withBadge(count: count, indicatorScale: indicatorScale)
            case .some(.unknown):
                newImage = resized(icon, to: iconRect).withDot(indicatorScale: indicatorScale)
            case .none:
                newImage = grayscale ? resized(icon, to: iconRect).grayscalePreservingAlpha() : resized(icon, to: iconRect)
            }
            button.image = newImage
            renderedBadgeImages[bundleID] = (badge: badge, indicatorScale: indicatorScale, grayscale: grayscale, image: newImage)
        }
    }

    /// Toast ordering key over persisted counts: 0 (none) < -1 (dot) < n>0
    /// (known). Raw comparison cannot express this since -1 < 0 numerically.
    private func badgeRank(_ persistedCount: Int) -> Int {
        switch persistedCount {
        case 0: return 0
        case -1: return 1
        default: return persistedCount + 1
        }
    }

    /// Returns a copy of `image` drawn into a canvas of `size`.
    private func resized(_ image: NSImage, to size: NSSize) -> NSImage {
        let result = NSImage(size: size)
        result.lockFocus()
        image.draw(in: NSRect(origin: .zero, size: size))
        result.unlockFocus()
        return result
    }

    // MARK: - Toast

    /// Shows a minimal NSPopover toast anchored to `button` when the badge count
    /// for an app increases. Replaces any currently visible toast and auto-dismisses
    /// after 3 seconds. No arrow (shouldHideAnchor), transient behavior.
    private func showToast(for app: MonitoredApp, badge: BadgeValue?, anchoredTo button: NSButton) {
        // Cancel any pending dismiss and close the current toast.
        toastDismissTask?.cancel()
        toastDismissTask = nil
        if let activeToastPanel { effects.closeToastPanel(activeToastPanel) }
        activeToastPanel = nil

        // Build the SwiftUI content and compute its ideal size.
        let hostingController = NSHostingController(rootView: ToastView(icon: app.icon, badge: badge))
        let contentSize = hostingController.sizeThatFits(in: NSSize(width: 300, height: 60))

        let panel = BadgeToastPanel(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.contentViewController = hostingController

        effects.showToastPanel(panel, button)
        activeToastPanel = panel

        // Schedule auto-dismiss after 3 seconds.
        let closePanel = effects.closeToastPanel
        let task = DispatchWorkItem { [weak self, weak panel] in
            if let panel { closePanel(panel) }
            if self?.activeToastPanel === panel {
                self?.activeToastPanel = nil
            }
        }
        toastDismissTask = task
        effects.scheduleDismiss(task)
    }

    private static func positionToastPanel(_ panel: NSPanel, anchoredTo button: NSButton) {
        guard let window = button.window,
              let screen = window.screen ?? NSScreen.main else { return }

        let buttonFrame = window.convertToScreen(button.convert(button.bounds, to: nil))
        let size = panel.frame.size
        let visibleFrame = screen.visibleFrame
        let gap: CGFloat = 8
        let maxX = max(visibleFrame.minX + gap, visibleFrame.maxX - size.width - gap)
        let x = min(max(buttonFrame.midX - size.width / 2, visibleFrame.minX + gap), maxX)
        let y = max(visibleFrame.minY + gap, buttonFrame.minY - size.height - gap)

        panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
        panel.orderFrontRegardless()
    }

    // MARK: - Badge status item actions

    @objc private func badgeStatusItemClicked(_ sender: NSButton) {
        let bundleID = badgeStatusItems.first(where: { $0.value.button == sender })?.key

        guard let bundleID = bundleID,
              let appURL = effects.resolveApplication(bundleID) else { return }

        effects.openApplication(appURL)
    }

    private func joinMeeting(_ event: CalendarEvent) {
        guard let url = event.meetingLink else { return }
        effects.openURL(url)
    }

    private func showPreferences() {
        onShowPreferences()
    }

    // MARK: - Keyboard shortcuts

    private func setupKeyboardShortcuts() {
        effects.registerShortcut(.openMenu) { [weak self] in
            self?.mainStatusItem?.button?.performClick(nil)
        }

        effects.registerShortcut(.joinNextMeeting) { [weak self] in
            guard let self,
                  let event = self.meetingManager.nextEvent else { return }
            self.joinMeeting(event)
        }

        effects.registerShortcut(.toggleCompanionChat) { [weak self] in
            guard let self, self.defaults.bool(forKey: Constants.Defaults.featureCompanion) else { return }
            self.effects.togglePanel()
        }
    }

    /// (Re)registers one global shortcut per rewrite template that has one
    /// assigned. Shortcuts for deleted templates are unregistered. The
    /// handler always re-reads the template list, so edits and deletions
    /// take effect without re-syncing.
    private func syncTemplateShortcuts() {
        let name = KeyboardShortcuts.Name.self
        let prefix = name.templateShortcutPrefix
        let libraryPrefix = "KeyboardShortcuts_"

        // Unregister shortcuts whose template no longer exists. Library keys
        // are scanned directly because the library has no list-all API.
        let templates = effects.loadTemplates()
        let liveTemplateIDs = Set(templates.map(\.id))
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(libraryPrefix + prefix) {
            let raw = String(key.dropFirst(libraryPrefix.count))
            let templateID = String(raw.dropFirst(prefix.count))
            if let uuid = UUID(uuidString: templateID), !liveTemplateIDs.contains(uuid) {
                effects.setShortcut(nil, name.rewriteTemplate(uuid))
            }
        }

        for template in templates {
            let shortcutName = name.rewriteTemplate(template.id)
            guard effects.getShortcut(shortcutName) != nil else { continue }
            // onKeyUp appends, so a stale handler from the previous sync would
            // fire alongside the new one and start duplicate rewrites.
            effects.removeShortcutHandler(shortcutName)
            effects.registerShortcut(shortcutName) { [weak self] in
                guard let self, self.defaults.bool(forKey: Constants.Defaults.featureCompanion),
                      let client = self.effects.makeClient(template.modelID) else { return }
                self.effects.toast("Rewriting with \(template.name)…", "wand.and.stars", 1.2)
                self.runTemplateRewrite(templateID: template.id, client: client)
            }
        }
    }

    private func runTemplateRewrite(templateID: UUID, client: LLMClient) {
        guard let template = effects.loadTemplates().first(where: { $0.id == templateID }) else { return }
        effects.rewrite(template, client)
    }

    private func observeTemplateStore() {
        notifications.addObserver(
            forName: TemplateStore.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.syncTemplateShortcuts()
        }
    }
}

// MARK: - NSMenuDelegate

extension StatusBarController: NSMenuDelegate {
    /// Called by AppKit right before the menu is displayed. At this point all
    /// @Published properties are fully committed (no willSet in flight), so we
    /// always read accurate state. This replaces the old updateMenu() + observer
    /// pattern which suffered from @Published willSet stale-value reads.
    func menuWillOpen(_ menu: NSMenu) {
        let fresh = MenuBuilder.build(
            events: meetingManager.events,
            nextEvent: meetingManager.nextEvent,
            isLoading: meetingManager.isLoading,
            noSleepManager: noSleepManager,
            onJoinMeeting: { [weak self] event in self?.joinMeeting(event) },
            onDismissEvent: { [weak self] eventID in self?.meetingManager.dismissEvent(eventID) },
            onMarkRecentAsRead: { [weak self] eventID in self?.meetingManager.markRecentAsRead(eventID) },
            onToggleNoSleep: { [weak self] in self?.noSleepManager.toggle() },
            onActivateNoSleep: { [weak self] duration in self?.noSleepManager.activate(duration: duration) },
            onDeactivateNoSleep: { [weak self] in self?.noSleepManager.deactivate() },
            onShowPreferences: { [weak self] in self?.showPreferences() },
            onQuit: { [weak self] in self?.effects.quit() },
            onToggleCompanionChat: { [weak self] in
                guard let self, self.defaults.bool(forKey: Constants.Defaults.featureCompanion) else { return }
                self.effects.togglePanel()
            },
            showEvents: isCalendarFeatureEnabled,
            showNoSleep: isNoSleepFeatureEnabled,
            showCompanion: isCompanionFeatureEnabled,
            pendingRSVPEvents: meetingManager.pendingRSVPEvents,
            onRespondInvite: { [weak self] event, status in self?.effects.answerInvite(event, status) },
            onOpenInviteInCalendar: { [weak self] event in self?.effects.openInviteInCalendar(event) },
            recentEvents: meetingManager.recentEvents,
            timeChangedEvents: meetingManager.timeChangedEvents,
            onMarkAllRecentAsRead: { [weak self] in self?.meetingManager.markAllRecentAsRead() },
            onDismissAllRecentEvents: { [weak self] in self?.meetingManager.dismissAllRecentEvents() },
            onMarkTimeChangedAsRead: { [weak self] event in self?.meetingManager.markTimeChangedAsRead(event) },
            onMarkAllTimeChangedAsRead: { [weak self] in self?.meetingManager.markAllTimeChangedAsRead() },
            onDismissAllTimeChanged: { [weak self] in self?.meetingManager.dismissAllTimeChanged() },
            defaults: defaults
        )

        // Transfer items from the freshly-built menu into the persistent menu object.
        // NSMenuItem can only belong to one NSMenu at a time, so we remove each item
        // from `fresh` before inserting it into `menu`.
        menu.removeAllItems()
        while fresh.numberOfItems > 0 {
            guard let item = fresh.item(at: 0) else { break }
            fresh.removeItem(at: 0)
            menu.addItem(item)
        }
    }
}
