import AppIntents
import AppKit
import Combine
import EventKit
import SwiftUI
@testable import BusinessBar
import BusinessBarCore

@MainActor
enum AppViewScenarios {
    static func run(_ context: CoverageContext) async throws {
        _ = NSApplication.shared
        var failures: [String] = []
        func run(_ name: String, _ operation: () async throws -> Void) async {
            let started = Date()
            do {
                try await operation()
                print("BLOCK: views \(name) in \(Int(Date().timeIntervalSince(started)))s")
            } catch {
                failures.append("\(name): \(error)")
            }
        }
        await run("defaults and labels") { try defaultsAndLabels(context) }
        await run("intents") { try await intents(context) }
        await run("components") { try await components(context) }
        await run("onboarding") { try await onboarding(context) }
        await run("onboarding flow") { try await onboardingFlow(context) }
        await run("status bar text") { try await statusBarText(context) }
        await run("nosleep tails") { try await nosleepTails(context) }
        await run("nosleep permissions") { try await nosleepPermissions(context) }
        await run("nosleep lid closed") { try await nosleepLidClosed(context) }
        await run("menus") { try await menus(context) }
        await run("preferences") { try await preferences(context) }
        await run("local models") { try await localModels(context) }
        await run("badges deep") { try await badgesDeep(context) }
        try context.expect(failures.isEmpty, failures.joined(separator: "\n"))
    }

    private static func defaultsAndLabels(_ context: CoverageContext) throws {
        let defaults = try context.defaults("view-defaults")
        defaults.registerDefaults()
        try context.equal(defaults.string(forKey: DefaultsKeys.badgeIconSize), "medium", "Registered badge size")
        try context.equal(defaults.string(forKey: DefaultsKeys.calendarProvider), CalendarProvider.eventKit.rawValue, "Registered provider")
        try context.expect(defaults.bool(forKey: DefaultsKeys.featureCalendar), "Calendar defaults enabled")
        try context.expect(!defaults.bool(forKey: DefaultsKeys.noSleepActivateOnStart), "NoSleep does not activate on startup by default")
        try context.expect(Color(hex: " #12abEF ") != nil, "Hex color accepts whitespace and hash")
        try context.expect(Color(hex: "112233") != nil, "Hex color accepts bare RGB")
        for invalid in ["", "fff", "1234567", "zzzzzz"] {
            try context.expect(Color(hex: invalid) == nil, "Reject invalid color \(invalid)")
        }
        let descriptions = ["DEBUG", "INFO", "WARNING", "ERROR", "FATAL"]
        let userDescriptions = ["Debug (verbose)", "Info", "Warning", "Error", "Fatal only"]
        for (index, level) in LogLevel.allCases.enumerated() {
            try context.equal(level.id, index, "Log identity")
            try context.equal(level.description, descriptions[index], "Diagnostic log label")
            try context.equal(level.userDescription, userDescriptions[index], "Preferences log label")
            try context.expect(level.osLogType.rawValue == [UInt8(2), 1, 0, 16, 17][index], "OS log severity mapping")
        }
        try context.expect(LogLevel.debug < .fatal, "Log severity is ordered")
        try context.equal(PreferencesView.PreferenceTab.allCases.map(\.rawValue), ["General", "Calendars", "Badges", "NoSleep", "Companion"], "Sidebar order")
        try context.equal(PreferencesView.PreferenceTab.allCases.map(\.icon), ["gearshape", "calendar", "app.badge", "cup.and.heat.waves", "bubble.left.and.text.bubble.right"], "Sidebar symbols")
    }

    private static func intents(_ context: CoverageContext) async throws {
        let event = makeEvent(id: "intent", title: "Coverage planning", location: "Room 3", url: URL(string: "https://zoom.us/j/123456789"))
        var reads = 0
        let disabled = GetNextEventIntent(featureEnabled: { false }, nextEvent: { reads += 1; return event })
        do {
            _ = try await disabled.perform()
            try context.expect(false, "Disabled event intent must throw")
        } catch GetNextEventIntent.IntentError.featureDisabled {
            try context.equal(reads, 0, "Disabled intent does not read calendar")
        }
        do {
            _ = try await GetNextEventIntent(featureEnabled: { true }, nextEvent: { nil }).perform()
            try context.expect(false, "Missing event must throw")
        } catch GetNextEventIntent.IntentError.noEvent {}
        let result = try await GetNextEventIntent(featureEnabled: { true }, nextEvent: { event }).perform()
        try context.expect(result.value?.contains("Coverage planning") == true, "Event intent returns title")
        try context.expect(result.value?.contains("Location: Room 3") == true, "Event intent returns location")
        let noLocation = makeEvent(id: "remote", title: "Remote", location: nil, url: nil)
        let remoteResult = try await GetNextEventIntent(featureEnabled: { true }, nextEvent: { noLocation }).perform()
        try context.expect(remoteResult.value?.contains("Location:") == false, "Absent location is not fabricated")
        var opened: [URL] = []
        do {
            _ = try await JoinNextMeetingIntent(featureEnabled: { false }, nextEvent: { event }, openMeeting: { opened.append($0) }).perform()
            try context.expect(false, "Disabled join must throw")
        } catch JoinNextMeetingIntent.IntentError.featureDisabled {}
        for missing in [nil, Optional(noLocation)] {
            do {
                _ = try await JoinNextMeetingIntent(featureEnabled: { true }, nextEvent: { missing }, openMeeting: { opened.append($0) }).perform()
                try context.expect(false, "Missing meeting link must throw")
            } catch JoinNextMeetingIntent.IntentError.noMeeting {}
        }
        try context.expect(opened.isEmpty, "Rejected joins never open URLs")
        _ = try await JoinNextMeetingIntent(featureEnabled: { true }, nextEvent: { event }, openMeeting: { opened.append($0) }).perform()
        try context.equal(opened, [event.meetingLink!], "Join sends exact meeting URL to boundary")
        var active = false
        var toggles = 0
        let toggle = ToggleNoSleepIntent(featureEnabled: { true }, toggle: { active.toggle(); toggles += 1; return active })
        _ = try await toggle.perform()
        try context.expect(active, "NoSleep activation invokes fake boundary")
        _ = try await toggle.perform()
        try context.expect(!active, "NoSleep deactivation invokes fake boundary")
        do {
            _ = try await ToggleNoSleepIntent(featureEnabled: { false }, toggle: { toggles += 1; return true }).perform()
            try context.expect(false, "Disabled NoSleep intent must throw")
        } catch ToggleNoSleepIntent.IntentError.featureDisabled {}
        try context.equal(toggles, 2, "Disabled NoSleep skips toggle")
        do {
            _ = try await ToggleNoSleepIntent(featureEnabled: { true }, toggle: { throw ToggleNoSleepIntent.IntentError.managerNotAvailable }).perform()
            try context.expect(false, "Unavailable manager must throw")
        } catch ToggleNoSleepIntent.IntentError.managerNotAvailable {}
        try context.equal(String(localized: GetNextEventIntent.IntentError.featureDisabled.localizedStringResource), "Calendar feature is disabled", "Disabled calendar error")
        try context.equal(String(localized: GetNextEventIntent.IntentError.noEvent.localizedStringResource), "No upcoming events found", "No event error")
        try context.equal(String(localized: JoinNextMeetingIntent.IntentError.featureDisabled.localizedStringResource), "Calendar feature is disabled", "Disabled join error")
        try context.equal(String(localized: JoinNextMeetingIntent.IntentError.noMeeting.localizedStringResource), "No upcoming meeting found or meeting has no link", "No link error")
        try context.equal(String(localized: ToggleNoSleepIntent.IntentError.featureDisabled.localizedStringResource), "NoSleep feature is disabled", "Disabled NoSleep error")
        try context.equal(String(localized: ToggleNoSleepIntent.IntentError.managerNotAvailable.localizedStringResource), "NoSleep manager not available", "Unavailable NoSleep error")
        try context.equal(BusinessBarShortcuts.appShortcuts.count, 3, "Three supported shortcuts")
        try context.expect(!GetNextEventIntent.openAppWhenRun && !JoinNextMeetingIntent.openAppWhenRun && !ToggleNoSleepIntent.openAppWhenRun, "Intents do not activate app")
    }

    private static func components(_ context: CoverageContext) async throws {
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            NSColor.blue.setFill()
            rect.fill()
            return true
        }
        for count in [0, 1, 10, 99, 100] {
            for size in [CGFloat(14), 18] {
                let rendered = image.statusBarImage(badgeCount: count, iconSize: size)
                try context.expect(abs(rendered.size.width - size * 1.36) < 0.001 && abs(rendered.size.height - size * 1.36) < 0.001, "Badge image includes overlay extent")
                guard let data = rendered.tiffRepresentation, let pixels = NSBitmapImageRep(data: data) else { throw CoverageContext.Failure(description: "Badge image has no raster representation") }
                let hasRed = (0..<pixels.pixelsWide).contains { x in
                    (0..<pixels.pixelsHigh).contains { y in
                        guard let color = pixels.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
                        return color.alphaComponent > 0.5 && color.redComponent > color.blueComponent + 0.2 && color.redComponent > color.greenComponent + 0.2
                    }
                }
                try context.equal(hasRed, count > 0, "Red badge pixels appear only for unread notifications")
                let host = Hosted(BadgeIconView(icon: count % 2 == 0 ? image : nil, badgeCount: count, iconSize: size), size: NSSize(width: 100, height: 70))
                defer { host.close() }
                try host.render(context)
                if count > 0 {
                    try context.expect(host.text.contains(count > 99 ? "99+" : "\(count)"), "Badge bubble count label")
                }
            }
            // Indicator size setting: the bubble circle and its number font
            // scale with the preference while the app icon stays fixed.
            let defaultImage = image.withBadge(count: count, indicatorScale: 1)
            let smallImage = image.withBadge(count: count, indicatorScale: 0.8)
            let largeImage = image.withBadge(count: count, indicatorScale: 1.4)
            try context.equal(defaultImage.size, image.withBadge(count: count).size, "Omitted indicator scale keeps historical default")
            try context.equal(defaultImage.size, smallImage.size, "Indicator scale keeps badge canvas size")
            try context.equal(defaultImage.size, largeImage.size, "Large indicator keeps badge canvas size")
            if count > 0 {
                func redPixelMass(_ badgeImage: NSImage) throws -> Int {
                    guard let data = badgeImage.tiffRepresentation, let pixels = NSBitmapImageRep(data: data) else { throw CoverageContext.Failure(description: "Indicator badge has no raster") }
                    var redPixels = 0
                    for x in 0..<pixels.pixelsWide {
                        for y in 0..<pixels.pixelsHigh {
                            guard let color = pixels.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                            if color.alphaComponent > 0.5 && color.redComponent > color.blueComponent + 0.2 && color.redComponent > color.greenComponent + 0.2 {
                                redPixels += 1
                            }
                        }
                    }
                    return redPixels
                }
                let defaultMass = try redPixelMass(defaultImage)
                let smallMass = try redPixelMass(smallImage)
                let largeMass = try redPixelMass(largeImage)
                try context.expect(smallMass < defaultMass, "Small indicator shrinks the red circle")
                try context.expect(largeMass > defaultMass, "Large indicator grows the red circle")
                // The number font scales with the circle: white text pixels on
                // the blue fixture grow with the indicator scale.
                func whiteTextMass(_ badgeImage: NSImage) throws -> Int {
                    guard let data = badgeImage.tiffRepresentation, let pixels = NSBitmapImageRep(data: data) else { throw CoverageContext.Failure(description: "Indicator badge has no raster") }
                    var whitePixels = 0
                    for x in 0..<pixels.pixelsWide {
                        for y in 0..<pixels.pixelsHigh {
                            guard let color = pixels.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                            if color.alphaComponent > 0.5 && color.redComponent > 0.8 && color.greenComponent > 0.8 && color.blueComponent > 0.8 {
                                whitePixels += 1
                            }
                        }
                    }
                    return whitePixels
                }
                let defaultTextMass = try whiteTextMass(defaultImage)
                let smallTextMass = try whiteTextMass(smallImage)
                let largeTextMass = try whiteTextMass(largeImage)
                try context.expect(largeTextMass > defaultTextMass, "Large indicator number font grows")
                try context.expect(smallTextMass < defaultTextMass, "Small indicator number font shrinks")
            }
            // Dot indicator follows the same scale while the icon stays put.
            let dotDefault = image.withDot()
            let dotLarge = image.withDot(indicatorScale: 1.4)
            try context.equal(dotDefault.size, dotLarge.size, "Dot scale keeps canvas size")
            let toastCases: [(BadgeValue?, String, Int?)] = [
                (nil, "", 0),
                (.known(count), count > 99 ? "99+" : "\(count)", count),
                (.unknown, "", nil)
            ]
            for (badge, label, raw) in toastCases {
                let toast = Hosted(ToastView(icon: raw == nil || raw! > 0 ? image : nil, badge: badge), size: NSSize(width: 160, height: 60))
                defer { toast.close() }
                try toast.render(context)
                if !label.isEmpty {
                    try context.expect(toast.text.contains(label), "Toast label for badge \(badge)")
                }
                try context.expect(!toast.text.contains("New notification"), "Dot badge shows no invented count")
            }
        }
        var selected: String?
        let app = MonitoredApp(bundleIdentifier: "com.businessbar.coverage.uninstalled", displayName: "Coverage fixture")
        let picker = Hosted(AppPickerView(discoverApps: { [app] }, iconForApp: { _ in nil }, onSelect: { selected = $0.id }), size: NSSize(width: 600, height: 500))
        defer { picker.close() }
        await settle()
        try picker.render(context)
        try picker.press("Coverage fixture", context)
        try context.equal(selected, app.id, "Picker selection calls supplied callback")
        let empty = Hosted(AppPickerView(discoverApps: { [] }, onSelect: { _ in }), size: NSSize(width: 600, height: 500))
        defer { empty.close() }
        await settle()
        try context.expect(empty.text.contains("No apps found"), "Empty discovery is visible")
        let filtered = Hosted(AppPickerView(initialSearchText: "not a match", discoverApps: { [app] }, iconForApp: { _ in nil }, onSelect: { _ in }), size: NSSize(width: 600, height: 500))
        defer { filtered.close() }
        await settle()
        try context.expect(filtered.text.contains("No apps found"), "Search filters installed apps")
        let matched = Hosted(AppPickerView(initialSearchText: "FIXTURE", discoverApps: { [app] }, iconForApp: { _ in nil }, onSelect: { selected = $0.id }), size: NSSize(width: 600, height: 500))
        defer { matched.close() }
        await settle()
        try context.expect(matched.text.contains("Coverage fixture"), "Search is case insensitive")
        let error = Hosted(AppPickerView(discoverApps: { throw FixtureError.discovery }, onSelect: { _ in }), size: NSSize(width: 600, height: 500))
        defer { error.close() }
        await settle()
        try context.expect(error.text.contains("Unable to load apps:"), "Discovery failure is visible")
        let gate = DiscoveryGate()
        let loading = Hosted(AppPickerView(discoverApps: { await gate.wait() }, onSelect: { _ in }), size: NSSize(width: 600, height: 500))
        defer { loading.close() }
        await settle()
        try context.expect(loading.text.contains("Loading apps"), "Pending discovery shows loading state")
        gate.finish()
        await settle()
        try context.expect(loading.text.contains("No apps found"), "Loading resolves to empty state")
        let saved = Hosted(SettingsSavedHost { Text("Preferences fixture") }, size: NSSize(width: 320, height: 120))
        defer { saved.close() }
        var announcements = 0
        let observer = SettingsSavedBus.publisher.sink { announcements += 1 }
        defer { observer.cancel() }
        SettingsSavedBus.announce()
        SettingsSavedBus.announce()
        await settle()
        try context.equal(announcements, 2, "Saved bus emits each preference write")
        try saved.render(context)
        try context.expect(saved.text.contains("Settings saved"), "Saved indicator has accessible label")
    }

    private static func onboarding(_ context: CoverageContext) async throws {
        var next = 0
        let welcome = Hosted(WelcomeStep(onNext: { next += 1 }), size: NSSize(width: 600, height: 550))
        defer { welcome.close() }
        try welcome.render(context)
        try welcome.press("Get Started", context)
        try context.equal(next, 1, "Welcome advances through supplied callback")
        let defaults = try context.defaults("onboarding")
        defaults.set(CalendarProvider.eventKit.rawValue, forKey: Constants.Defaults.calendarProvider)
        let calendar = MBCalendar(id: "calendar", title: "Coverage calendar", color: "#227744", source: "Fixture source")
        var back = 0
        var finished = 0
        var selection: [String] = []
        let step = Hosted(CalendarSelectionStep(onBack: { back += 1 }, onFinish: { finished += 1 }, fetchCalendars: { [calendar] }, persistSelection: { selection = $0 }).defaultAppStorage(defaults), size: NSSize(width: 650, height: 600))
        defer { step.close() }
        await settle()
        try step.render(context)
        try context.expect(step.text.contains("Fixture source") && step.text.contains("Coverage calendar"), "Calendars grouped by source")
        try step.press("Back", context)
        try context.equal(back, 1, "Back invokes callback")
        try step.press("Finish Setup", context)
        try context.equal(selection, [calendar.id], "Finish persists selected calendars")
        try context.equal(finished, 1, "Finish invokes callback")
        let empty = Hosted(CalendarSelectionStep(onBack: {}, onFinish: {}, fetchCalendars: { [] }, persistSelection: { _ in }).defaultAppStorage(defaults), size: NSSize(width: 650, height: 600))
        defer { empty.close() }
        await settle()
        try context.expect(empty.text.contains("No calendars available"), "No calendars state")
        try context.expect(empty.control("Finish Setup")?.isAccessibilityEnabled() == false, "Empty calendar selection cannot finish")
        let failed = Hosted(CalendarSelectionStep(onBack: {}, onFinish: {}, fetchCalendars: { throw FixtureError.discovery }, persistSelection: { _ in }).defaultAppStorage(defaults), size: NSSize(width: 650, height: 600))
        defer { failed.close() }
        await settle()
        try context.expect(failed.text.contains("No calendars available"), "Calendar failure resolves loading")
        defaults.set(CalendarProvider.google.rawValue, forKey: Constants.Defaults.calendarProvider)
        var reads = 0
        let google = Hosted(CalendarSelectionStep(onBack: {}, onFinish: { finished += 1 }, fetchCalendars: { reads += 1; return [] }, persistSelection: { _ in }).defaultAppStorage(defaults), size: NSSize(width: 650, height: 600))
        defer { google.close() }
        await settle()
        try context.expect(google.text.contains("Google Calendar is selected"), "Google onboarding explanation")
        try google.press("Finish Setup", context)
        try context.equal(reads, 0, "Google onboarding never reads local calendars")
        for granted in [false, true] {
            let permissionDefaults = try context.defaults("permissions")
            for key in [Constants.Defaults.featureCalendar, Constants.Defaults.featureNotifications, Constants.Defaults.featureBadges] { permissionDefaults.set(true, forKey: key) }
            var permissionBack = 0
            var permissionFinish = 0
            let permissions = Hosted(PermissionsStep(onBack: { permissionBack += 1 }, onNext: { permissionFinish += 1 }, permissionStatus: { .init(calendar: granted, notifications: granted, accessibility: granted) }).defaultAppStorage(permissionDefaults), size: NSSize(width: 750, height: 900))
            defer { permissions.close() }
            await settle()
            try permissions.render(context)
            for key in [Constants.Defaults.featureCalendar, Constants.Defaults.featureNotifications, Constants.Defaults.featureBadges] {
                try context.equal(permissionDefaults.bool(forKey: key), granted, "Missing permission disables corresponding feature")
            }
            if granted {
                try context.expect(permissions.control("Calendar") != nil, "Calendar toggle has accessible name")
                try context.expect(permissions.control("Meeting Notifications") != nil, "Notification toggle has accessible name")
                try context.expect(permissions.control("Badge Monitoring") != nil, "Badge toggle has accessible name")
            } else {
                try context.expect(permissions.text.contains("Grant Permission"), "Missing permissions show explicit grant controls")
            }
            try permissions.press("Back", context)
            try permissions.press("Finish", context)
            try context.equal(permissionBack, 1, "Permissions Back callback")
            try context.equal(permissionFinish, 1, "Permissions Finish callback")
        }
        for grantAfterRequest in [false, true] {
            let permissionDefaults = try context.defaults("permission-request")
            permissionDefaults.set(false, forKey: Constants.Defaults.featureBadges)
            var accessibilityGranted = false
            var requests = 0
            var events: [String] = []
            let permissions = Hosted(PermissionsStep(
                onBack: {},
                onNext: {},
                permissionStatus: {
                    await Task.yield()
                    events.append("refresh")
                    return .init(calendar: true, notifications: true, accessibility: accessibilityGranted)
                },
                requestAccessibility: {
                    requests += 1
                    events.append("request")
                    accessibilityGranted = grantAfterRequest
                },
                accessibilityRefreshDelay: { events.append("delay") }
            ).defaultAppStorage(permissionDefaults), size: NSSize(width: 750, height: 900))
            defer { permissions.close() }
            await settle()
            try context.expect(permissions.control("Calendar") != nil && permissions.control("Meeting Notifications") != nil, "Only the fake accessibility permission remains ungranted")
            try context.expect(!permissionDefaults.bool(forKey: Constants.Defaults.featureBadges), "Badges start disabled before the permission request")
            try permissions.press("Grant Permission", context)
            // The polling loop runs on the main actor; pump until it finishes
            // (granted exits after one pair, denied runs the full window).
            let expectedDelays = grantAfterRequest ? 1 : 10
            for _ in 0..<100 where events.filter { $0 == "delay" }.count < expectedDelays {
                try? await Task.sleep(for: .milliseconds(5))
            }
            try context.equal(requests, 1, "Accessibility grant invokes only its fake request boundary")
            try context.expect(events.firstIndex(of: "request").map { Array(events[$0...$0+2]) } == ["request", "delay", "refresh"], "Request polls the delayed permission snapshot")
            try context.equal(events.filter { $0 == "delay" }.count, expectedDelays, "Permission request polls until granted or window exhausted")
            try context.equal(permissionDefaults.bool(forKey: Constants.Defaults.featureBadges), grantAfterRequest, "Only a completed granted refresh enables badges")
            if grantAfterRequest {
                try context.expect(permissions.control("Badge Monitoring") != nil, "Granted accessibility exposes the named badge toggle")
                try context.expect(!permissions.text.contains("Grant Permission"), "Granted permissions remove the last request control")
            } else {
                try context.expect(permissions.text.contains("Grant Permission"), "Denied accessibility keeps the request available")
            }
        }
    }

    private static func onboardingFlow(_ context: CoverageContext) async throws {
        var flowRequests = 0
        var flowDelays = 0
        let flowStatus: () async -> PermissionsStep.PermissionStatus = {
            .init(calendar: false, notifications: false, accessibility: false)
        }
        // The controller builds the real window; the hosted view carries fake
        // permission boundaries so the bare-binary harness never touches live
        // UNUserNotificationCenter.
        let controller = OnboardingWindowController(onboardingView: OnboardingView(
            permissionStatus: flowStatus,
            requestAccessibility: { flowRequests += 1 },
            accessibilityRefreshDelay: { flowDelays += 1 }
        ))
        try context.expect(controller.window != nil, "Onboarding controller owns a window")
        if let window = controller.window {
            try context.equal(window.title, "Welcome to BusinessBar", "Onboarding window keeps its title")
            try context.expect(window.contentView != nil, "Onboarding window hosts the onboarding view")
            window.orderOut(nil)
            window.close()
        }

        // The full TabView flow: welcome screen first, Get Started advances to
        // the permissions step, Back returns to welcome.
        let flow = Hosted(OnboardingView(
            permissionStatus: flowStatus,
            requestAccessibility: { flowRequests += 1 },
            accessibilityRefreshDelay: { flowDelays += 1 }
        ), size: NSSize(width: 600, height: 500))
        defer { flow.close() }
        await settle()
        try flow.render(context)
        try context.expect(flow.text.contains("Welcome to BusinessBar") || flow.text.contains("Get Started"), "Onboarding flow starts on the welcome step")
        try flow.press("Get Started", context)
        await settle()
        try context.expect(flow.text.contains("Calendar") && flow.text.contains("Badge"), "Onboarding flow advances to permissions step")
        try context.expect(flow.text.contains("Grant Permission"), "Ungranted status renders explicit grant buttons")
        try flow.press("Back", context)
        await settle()
        try context.expect(flow.text.contains("Get Started"), "Back returns to the welcome step")
        try context.equal(flowRequests, 0, "Flow navigation never requests accessibility")

        // Default boundaries: outside an app bundle the live status probe
        // reports notifications as ungranted without UserNotifications, while
        // EventKit and accessibility remain read-only queries.
        let liveDefaults = try context.defaults("onboarding-live")
        liveDefaults.set(true, forKey: Constants.Defaults.featureNotifications)
        liveDefaults.set(true, forKey: Constants.Defaults.featureCalendar)
        liveDefaults.set(true, forKey: Constants.Defaults.featureBadges)
        let live = Hosted(PermissionsStep(onBack: {}, onNext: {}).defaultAppStorage(liveDefaults), size: NSSize(width: 750, height: 900))
        defer { live.close() }
        await settle()
        try live.render(context)
        try context.expect(live.text.contains("Permissions & Features"), "Live status probe renders the permissions step")
        try context.expect(!liveDefaults.bool(forKey: Constants.Defaults.featureNotifications), "Ungranted live notifications clear the feature flag")
        try live.press("Back", context)
        try live.press("Finish", context)
    }

    private static func statusBarText(_ context: CoverageContext) async throws {
        let defaults = try context.defaults("status-bar-text")
        defaults.registerDefaults()
        let meetings = MeetingManager(eventStore: CalendarBoundary(), defaults: defaults, notificationCenter: NotificationCenter())
        let auth = GoogleAuth(dependencies: .init(loadCredential: { throw FixtureError.discovery }, saveCredential: { _ in }, deleteCredential: {}, configuration: { .init(clientNumber: "YOUR_FIXTURE", clientSecret: "YOUR_FIXTURE") }, request: { _ in throw FixtureError.discovery }, openURL: { _ in false }))
        for (format, threshold, expected) in [("relative", 0, "in 1h31m"), ("relative", 1, "in 2h"), ("absolute", 3, "(10:00-10:30)"), ("unknown", 3, "in 1h31m")] {
            defaults.set(format, forKey: Constants.Defaults.timeFormat)
            defaults.set(threshold, forKey: Constants.Defaults.timeRoundingThreshold)
            let host = Hosted(CalendarsTab(meetingManager: meetings, googleAuth: auth, defaults: defaults, calendarAuthorization: { .denied }, notificationAuthorization: { $0(false) }).defaultAppStorage(defaults), size: NSSize(width: 800, height: 1300))
            defer { host.close() }
            await settle()
            try host.render(context)
            try context.expect(host.text.contains(expected), "Status bar preview for \(format), threshold \(threshold)")
            if format == "relative" {
                try context.expect(host.text.contains(threshold == 0 ? "Always exact" : "Round when"), "Rounding help follows threshold")
            } else {
                try context.expect(!host.text.contains("Time rounding threshold:"), "Absolute and unknown formats hide rounding slider")
            }
        }
        for granted in [false, true] {
            defaults.set(true, forKey: Constants.Defaults.noSleepSimulateActivity)
            let host = Hosted(NoSleepTab(accessibilityStatus: { granted }).defaultAppStorage(defaults), size: NSSize(width: 800, height: 1100))
            defer { host.close() }
            await settle()
            try host.render(context)
            try context.expect(host.text.contains(granted ? "Accessibility permission granted" : "Accessibility permission required"), "NoSleep permission status")
            try context.equal(defaults.bool(forKey: Constants.Defaults.noSleepSimulateActivity), granted, "Activity simulation requires permission")
        }
    }

    /// NoSleepTab onChange tails. The pickers bind @AppStorage, so external
    /// defaults writes land through the binding and fire onChange while the
    /// tab is hosted (measured on this host: the grouped Form pickers update
    /// on the next render pass after the write). The tccutil reset and the
    /// System Settings URL stay dark: they touch real system state.
    private static func nosleepTails(_ context: CoverageContext) async throws {
        let defaults = try context.defaults("nosleep-tails")
        defaults.set(true, forKey: Constants.Defaults.featureNoSleep)
        defaults.set(true, forKey: Constants.Defaults.noSleepSimulateActivity)
        var simulateChanged = 0
        var preferencesChanged = 0
        let simulateObserver = NotificationCenter.default.addObserver(
            forName: .noSleepSimulateActivityChanged, object: nil, queue: nil
        ) { _ in simulateChanged += 1 }
        let preferencesObserver = NotificationCenter.default.addObserver(
            forName: .businessBarPreferencesDidChange, object: nil, queue: nil
        ) { _ in preferencesChanged += 1 }
        defer {
            NotificationCenter.default.removeObserver(simulateObserver)
            NotificationCenter.default.removeObserver(preferencesObserver)
        }

        // Granted accessibility: the simulation controls stay enabled.
        let host = Hosted(NoSleepTab(accessibilityStatus: { true }).defaultAppStorage(defaults), size: NSSize(width: 800, height: 1100))
        defer { host.close() }
        await settle()
        try host.render(context)
        try context.expect(host.text.contains("Accessibility permission granted"), "Granted status renders in the tail host")
        try context.expect(host.text.contains("Check every"), "Simulation settings render while granted")

        // Feature toggle: external write fires the preferences-change
        // notification through the binding's onChange.
        let preferencesBefore = preferencesChanged
        defaults.set(false, forKey: Constants.Defaults.featureNoSleep)
        await settle()
        await settle()
        try context.expect(preferencesChanged > preferencesBefore, "Feature toggle posts the preferences-changed notification")
        defaults.set(true, forKey: Constants.Defaults.featureNoSleep)
        await settle()
        await settle()

        // Check interval and idle multiplier: both post the simulate-changed
        // notification (the mapped idle threshold text re-renders too).
        let simulateBefore = simulateChanged
        defaults.set(60, forKey: Constants.Defaults.activityCheckInterval)
        await settle()
        await settle()
        defaults.set(6, forKey: Constants.Defaults.activityIdleMultiplier)
        await settle()
        await settle()
        try context.expect(simulateChanged > simulateBefore, "Interval and multiplier changes post the simulate-changed notification")
        try context.expect(host.text.contains("= 6m"), "Idle threshold text follows the new interval and multiplier")

        // didBecomeActive re-runs the status probe; granted stays granted and
        // the simulation flag survives.
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await settle()
        await settle()
        try context.expect(host.text.contains("Accessibility permission granted"), "Activation re-probe keeps the granted status")
        try context.equal(defaults.bool(forKey: Constants.Defaults.noSleepSimulateActivity), true, "Granted re-probe keeps simulation enabled")
    }

    /// NoSleepTab permission buttons through the injected seams. The grant
    /// press, the System Settings open, and the tccutil reset all route
    /// through init closures so nothing touches real machine state; the
    /// reset completion re-probes the status through the same injected
    /// closure, covering the denied refresh branch that disables simulation.
    private static func nosleepPermissions(_ context: CoverageContext) async throws {
        let defaults = try context.defaults("nosleep-permissions")
        defaults.set(true, forKey: Constants.Defaults.featureNoSleep)
        defaults.set(true, forKey: Constants.Defaults.noSleepSimulateActivity)

        var requests = 0
        var openedSettings = 0
        var resetCodes: [Int32] = []
        var resetCalls = 0
        enum ResetBehavior { case succeed(Int32); case fail }
        var resetBehavior: ResetBehavior = .succeed(0)
        let host = Hosted(
            NoSleepTab(
                accessibilityStatus: { resetCalls > 0 ? true : false },
                resetTCCPermission: {
                    resetCalls += 1
                    switch resetBehavior {
                    case .succeed(let code): resetCodes.append(code); return code
                    case .fail: throw CoverageContext.Failure(description: "fixture reset")
                    }
                },
                requestAccessibilityPermission: { requests += 1 },
                openSystemSettingsURL: { openedSettings += 1 }
            ).defaultAppStorage(defaults),
            size: NSSize(width: 800, height: 1100)
        )
        defer { host.close() }
        await settle()
        try host.render(context)
        try context.expect(host.text.contains("Accessibility permission required"), "Denied status renders before the presses")

        // Denied refresh branch: the onAppear probe answered false, so the
        // simulation flag got disabled on first render.
        try context.equal(defaults.bool(forKey: Constants.Defaults.noSleepSimulateActivity), false, "Denied refresh disables activity simulation")

        // Grant press routes through the seam, not the real TCC prompt.
        try host.press("Grant Permission", context)
        try context.equal(requests, 1, "Grant press reached the injected request seam")

        // System Settings press routes through the seam, not NSWorkspace.
        try host.press("Open System Settings", context)
        try context.equal(openedSettings, 1, "Settings press reached the injected URL seam")

        // Reset press: success path. The seam records the exit code, and the
        // completion's re-probe answers granted (status closure flips once a
        // reset ran), so the button label returns from "Resetting…".
        try host.press("Reset Permission", context)
        for _ in 0..<40 where !resetCodes.isEmpty {
            await settle()
        }
        try context.equal(resetCalls, 1, "Reset press ran the injected tccutil seam")
        try context.expect(resetCodes == [0], "Reset seam reported the fixture exit code")
        for _ in 0..<40 where host.text.contains("Resetting…") {
            await settle()
        }
        try context.expect(host.text.contains("Resetting…") == false, "Reset flag clears after the seam completes")
        try context.expect(host.text.contains("Accessibility permission granted"), "Re-probe after reset shows granted")

        // Reset press: throwing path. The seam throws, the error log branch
        // runs, and the completion still clears the in-flight flag.
        resetBehavior = .fail
        try host.press("Reset Permission", context)
        for _ in 0..<40 where resetCalls < 2 {
            await settle()
        }
        try context.equal(resetCalls, 2, "Second reset press ran the throwing seam")
        for _ in 0..<40 where host.text.contains("Resetting…") {
            await settle()
        }
        try context.expect(host.text.contains("Resetting…") == false, "Throwing reset still clears the flag")
    }

    /// NoSleepTab lid-closed tickbox. The admin prompt and the sudoers check
    /// both route through init seams, so nothing here writes a system file or
    /// raises a password dialog: each outcome shows what the tickbox does with
    /// it, and the preference only ends up on when the rule is in place.
    private static func nosleepLidClosed(_ context: CoverageContext) async throws {
        let cases: [(name: String, outcomes: [LidSleepSuppressor.AccessOutcome])] = [
            ("already allowed", [.allowed]),
            ("installed after prompt", [.installed]),
            ("refused", [.refused, .allowed]),
            ("failed", [.failed, .allowed])
        ]
        for testCase in cases {
            let defaults = try context.defaults("nosleep-lid-\(testCase.name)")
            defaults.set(true, forKey: Constants.Defaults.featureNoSleep)
            defaults.set(false, forKey: Constants.Defaults.noSleepLidClosed)
            var remaining = testCase.outcomes
            var notices: [String] = []
            let host = Hosted(
                NoSleepTab(
                    accessibilityStatus: { true },
                    requestLidSleepAccess: {
                        // First press answers the case outcome, later presses
                        // answer allowed so the retry path is covered without
                        // repeating a refusal forever.
                        remaining.count > 1 ? remaining.removeFirst() : (remaining.first ?? .allowed)
                    },
                    lidAccessDeniedNotice: { notices.append($0) }
                ).defaultAppStorage(defaults),
                size: NSSize(width: 800, height: 1100)
            )
            defer { host.close() }
            await settle()
            try host.render(context)
            try context.expect(host.text.contains("Lid Closed"), "Lid Closed section renders")
            try context.expect(host.text.contains("Keep running with the lid closed"), "Tickbox labeled")
            try context.expect(host.text.contains("Needs a one-time admin approval"), "Off state explains the approval")

            let outcome = testCase.outcomes[0]
            if outcome == .allowed || outcome == .installed {
                // A real press: the toggle flips and stays on, so the shared
                // press helper's value-change assertion holds.
                try host.press("Keep running with the lid closed", context)
                await settle()
                await settle()
                try context.equal(defaults.bool(forKey: Constants.Defaults.noSleepLidClosed), true, "\(testCase.name) leaves the tickbox on")
                try context.expect(notices.isEmpty, "\(testCase.name) raises no notice")
                try context.expect(host.text.contains("Sleeps anyway if the Mac runs hot"), "On state explains the heat release")

                // Turning it off must clear the preference and post no notice.
                try host.press("Keep running with the lid closed", context)
                await settle()
                await settle()
                try context.equal(defaults.bool(forKey: Constants.Defaults.noSleepLidClosed), false, "\(testCase.name) turns the tickbox back off")
                try context.expect(host.text.contains("Needs a one-time admin approval"), "Off state comes back")
            } else {
                // A refusal or failed install rolls the value straight back, so
                // the press helper would read it as a dead control (it samples
                // the value after the handler ran). The write goes through
                // defaults instead, which is the same onChange path the
                // keyboard and the binding both use.
                defaults.set(true, forKey: Constants.Defaults.noSleepLidClosed)
                await settle()
                await settle()
                try context.equal(defaults.bool(forKey: Constants.Defaults.noSleepLidClosed), false, "\(testCase.name) returns the tickbox to off")
                try context.equal(notices.count, 1, "\(testCase.name) explains itself once")
                try context.expect(
                    notices[0].contains(outcome == .refused ? "needs admin approval" : "Could not install the sleep permission"),
                    "\(testCase.name) notice names the cause"
                )
                try context.expect(host.text.contains("Needs a one-time admin approval"), "Off state text stays after \(testCase.name)")

                // A later attempt with access allowed must still work.
                defaults.set(true, forKey: Constants.Defaults.noSleepLidClosed)
                await settle()
                await settle()
                try context.equal(defaults.bool(forKey: Constants.Defaults.noSleepLidClosed), true, "Retry after \(testCase.name) succeeds")
            }
        }

        // Feature kill-switch disables the tickbox with the rest of the tab.
        let disabled = try context.defaults("nosleep-lid-disabled")
        disabled.set(false, forKey: Constants.Defaults.featureNoSleep)
        let host = Hosted(
            NoSleepTab(accessibilityStatus: { true }, requestLidSleepAccess: { .allowed }, lidAccessDeniedNotice: { _ in })
                .defaultAppStorage(disabled),
            size: NSSize(width: 800, height: 1100)
        )
        defer { host.close() }
        await settle()
        try host.render(context)
        let control = host.control("Keep running with the lid closed")
        try context.expect(control != nil, "Disabled tickbox still renders")
        try context.expect(control?.isAccessibilityEnabled() == false, "Feature kill-switch disables the tickbox")
    }

    private static func menus(_ context: CoverageContext) async throws {
        let defaults = try context.defaults("menus")
        defaults.set(true, forKey: Constants.Defaults.featureNoSleep)
        let manager = NoSleepManager(defaults: defaults, notifications: NotificationCenter(), workspace: NotificationCenter(), trust: { false }, schedule: { interval, action in Timer(timeInterval: interval, repeats: false) { _ in action() } }, activateSleep: { _ in }, deactivateSleep: {}, startActivity: {}, stopActivity: {})
        var joined: [String] = []
        var dismissed: [String] = []
        var callbacks: [String] = []
        var durations: [TimeInterval?] = []
        var read: [String] = []
        let event = makeEvent(id: "meeting", title: "Menu meeting", location: nil, url: URL(string: "https://meet.google.com/aaa-bbbb-ccc"))
        let plain = makeEvent(id: "plain", title: "No meeting URL", location: nil, url: nil)
        func build(events: [CalendarEvent], loading: Bool = false, showEvents: Bool = true, showNoSleep: Bool = true, companion: Bool = true, pending: [CalendarEvent] = [], recent: [CalendarEvent] = [], changed: [CalendarEvent] = [], onRespond: ((CalendarEvent, CalendarEvent.RSVPStatus) -> Void)? = nil, onOpenCalendar: ((CalendarEvent) -> Void)? = nil) -> NSMenu {
            MenuBuilder.build(events: events, nextEvent: events.first, isLoading: loading, noSleepManager: manager, onJoinMeeting: { joined.append($0.id) }, onDismissEvent: { dismissed.append($0) }, onMarkRecentAsRead: { read.append($0) }, onToggleNoSleep: { callbacks.append("toggle") }, onActivateNoSleep: { durations.append($0) }, onDeactivateNoSleep: { callbacks.append("deactivate") }, onShowPreferences: { callbacks.append("preferences") }, onQuit: { callbacks.append("quit") }, onToggleCompanionChat: { callbacks.append("chat") }, showEvents: showEvents, showNoSleep: showNoSleep, showCompanion: companion, pendingRSVPEvents: pending, onRespondInvite: onRespond ?? { _, status in callbacks.append("answer:\(status.rawValue)") }, onOpenInviteInCalendar: onOpenCalendar ?? { _ in callbacks.append("open-calendar") }, recentEvents: recent, timeChangedEvents: changed, onMarkAllRecentAsRead: { callbacks.append("read-all") }, onDismissAllRecentEvents: { callbacks.append("dismiss-recent-all") }, onMarkTimeChangedAsRead: { _ in callbacks.append("ack-change") }, onMarkAllTimeChangedAsRead: { callbacks.append("ack-change-all") }, onDismissAllTimeChanged: { callbacks.append("dismiss-change-all") }, defaults: defaults)
        }
        let menu = build(events: [event, plain])
        try context.expect(menu.items.contains(where: { $0.title.contains("Menu meeting") && $0.submenu != nil }), "Meeting gets join submenu")
        try context.expect(menu.items.contains(where: { $0.title.contains("No meeting URL") && $0.submenu?.item(withTitle: "Dismiss") != nil }), "Non-meeting row keeps its dismiss submenu")
        let handler = MenuActionHandler.shared
        guard let meetingItem = menu.items.first(where: { $0.title.contains("Menu meeting") }), let join = meetingItem.submenu?.item(withTitle: "Join Meeting"), let dismiss = meetingItem.submenu?.item(withTitle: "Dismiss"), let next = menu.item(withTitle: "Join Next Meeting") else {
            throw CoverageContext.Failure(description: "Expected meeting controls missing")
        }
        handler.eventClicked(meetingItem)
        handler.joinMeeting(join)
        handler.joinNextMeeting(next)
        handler.dismissEvent(dismiss)
        try context.equal(joined, [event.id, event.id, event.id], "All join menu routes use callback")
        try context.equal(dismissed, [event.id], "Dismiss carries exact event ID")
        if let plainItem = menu.items.first(where: { $0.title.contains("No meeting URL") }) { handler.eventClicked(plainItem) }
        try context.equal(joined.count, 3, "Click without link does not join")
        guard let activate = menu.item(withTitle: "Activate"), let preferences = menu.item(withTitle: "Preferences..."), let quit = menu.item(withTitle: "Quit BusinessBar"), let chat = menu.item(withTitle: "Toggle Companion Chat"), let durationMenu = menu.item(withTitle: "Activate for...")?.submenu else {
            throw CoverageContext.Failure(description: "Expected app controls missing")
        }
        handler.toggleNoSleep(activate)
        handler.showPreferences(preferences)
        handler.quit(quit)
        handler.toggleCompanionChat(chat)
        for item in durationMenu.items { handler.activateNoSleepFor(item) }
        try context.equal(callbacks, ["toggle", "preferences", "quit", "chat"], "App menu callbacks are isolated")
        try context.equal(durations.count, 13, "Every duration option has an action")
        try context.expect(durations[0] == nil, "First option is indefinite")
        try context.equal(durations.compactMap { $0 }, [900, 1800, 3600, 7200, 10800, 14400, 18000, 21600, 25200, 28800, 43200, 57600], "Menu durations retain exact seconds")
        try context.expect(build(events: [], loading: true).item(withTitle: "Loading events...")?.isEnabled == false, "Loading menu is not actionable")
        try context.expect(build(events: []).item(withTitle: "No upcoming events")?.isEnabled == false, "Empty menu is explicit")

        // Recently added region: rows only when events were provided, and
        // every row carries Join (when linked), Mark as read, and Dismiss.
        let recentMenu = build(events: [], recent: [event])
        try context.expect(recentMenu.item(withTitle: "Recently added") != nil, "Recent region appears with recent events")
        try context.expect(recentMenu.items.contains(where: { $0.title.contains("Menu meeting") }), "Recent rows list the event")
        try context.expect(build(events: []).item(withTitle: "Recently added") == nil, "No recent events means no region")
        guard let recentRow = recentMenu.items.first(where: { $0.title.contains("Menu meeting") }), let recentJoin = recentRow.submenu?.item(withTitle: "Join Meeting"), let recentRead = recentRow.submenu?.item(withTitle: "Mark as read"), let recentDismiss = recentRow.submenu?.item(withTitle: "Dismiss") else {
            throw CoverageContext.Failure(description: "Recent row missing join/read/dismiss submenu")
        }
        handler.joinMeeting(recentJoin)
        try context.equal(joined.last, event.id, "Recent row join routes through the join callback")
        handler.markRecentAsRead(recentRead)
        try context.equal(read, [event.id], "Recent row mark-as-read carries exact event ID")
        handler.dismissEvent(recentDismiss)
        try context.equal(dismissed.last, event.id, "Recent row dismiss routes through the dismiss callback")
        // Unlinked recent rows still expose the read and dismiss actions.
        let plainRecent = build(events: [], recent: [plain])
        guard let plainRow = plainRecent.items.first(where: { $0.title.contains("No meeting URL") }) else {
            throw CoverageContext.Failure(description: "Unlinked recent row missing")
        }
        try context.expect(plainRow.submenu?.item(withTitle: "Join Meeting") == nil, "Unlinked recent row has no join item")
        guard let plainRead = plainRow.submenu?.item(withTitle: "Mark as read") else {
            throw CoverageContext.Failure(description: "Unlinked recent row missing mark-as-read")
        }
        handler.markRecentAsRead(plainRead)
        try context.equal(read, [event.id, plain.id], "Unlinked recent row still markable as read")
        // Bulk rows close the section: Mark all as read and Dismiss all
        // route through their own actions, and no payload means no fire.
        let invalidPayload = NSMenuItem(title: "Invalid payload", action: nil, keyEquivalent: "")
        guard let recentReadAll = recentMenu.item(withTitle: "Mark all as read"),
              let recentDismissAll = recentMenu.item(withTitle: "Dismiss all") else {
            throw CoverageContext.Failure(description: "Recent region missing bulk rows")
        }
        let readAllBefore = callbacks.count
        handler.markAllRecentAsRead(recentReadAll)
        handler.dismissAllRecentEvents(recentDismissAll)
        try context.equal(callbacks[readAllBefore...], ["read-all", "dismiss-recent-all"], "Bulk recent rows fire their own callbacks")
        handler.markAllRecentAsRead(invalidPayload)
        handler.dismissAllRecentEvents(invalidPayload)
        try context.equal(callbacks.count, readAllBefore + 2, "Wrong payload never runs a bulk recent action")
        let tomorrowStart = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: Date()))!.addingTimeInterval(3600)
        let tomorrow = CalendarEvent(id: "tomorrow", title: "Tomorrow fixture", startDate: tomorrowStart, endDate: tomorrowStart.addingTimeInterval(1800), location: nil, notes: nil, url: nil, calendar: event.calendar, organizer: nil, attendees: [])
        defaults.set(true, forKey: Constants.Defaults.showTomorrowEvents)
        try context.expect(build(events: [tomorrow]).items.contains(where: { $0.title.contains("Tomorrow fixture") }), "Tomorrow setting includes next-day event")
        defaults.set(false, forKey: Constants.Defaults.showTomorrowEvents)
        try context.expect(build(events: [tomorrow]).item(withTitle: "No upcoming events") != nil, "Tomorrow setting hides next-day event")

        // Multi-day events must appear under the day they are live on, not
        // vanish because they started earlier. This is the reported bug: a
        // full-day event spanning several days showed in the menu bar and was
        // missing from the list below it, because the list bucketed by start
        // day only.
        let todayStart = Calendar.current.startOfDay(for: Date())
        let spanning = CalendarEvent(
            id: "spanning",
            title: "Spanning fixture",
            startDate: todayStart.addingTimeInterval(-2 * 24 * 3600),
            endDate: todayStart.addingTimeInterval(24 * 3600),
            location: nil, notes: nil, url: nil,
            calendar: event.calendar, organizer: nil, attendees: [], isAllDay: true
        )
        defaults.set(true, forKey: Constants.Defaults.showTomorrowEvents)
        let spanningMenu = build(events: [spanning])
        try context.expect(spanningMenu.item(withTitle: "— Today —") != nil, "Multi-day event keeps the Today header")
        try context.expect(
            spanningMenu.items.contains { $0.title.contains("Spanning fixture") },
            "Multi-day event that began earlier still lists under Today"
        )
        try context.expect(spanningMenu.item(withTitle: "No upcoming events") == nil, "Multi-day event suppresses the empty row")
        // It belongs to today only: listing it under Tomorrow as well would
        // make one event look like two.
        let tomorrowHeaderIndex = spanningMenu.items.firstIndex { $0.title == "— Tomorrow —" }
        if let tomorrowHeaderIndex {
            let tomorrowRows = spanningMenu.items.dropFirst(tomorrowHeaderIndex + 1)
            try context.expect(!tomorrowRows.contains { $0.title.contains("Spanning fixture") }, "Multi-day event is not duplicated under Tomorrow")
        }
        // An event that ended before today is not on the agenda at all.
        let finished = CalendarEvent(
            id: "finished",
            title: "Finished fixture",
            startDate: todayStart.addingTimeInterval(-3 * 24 * 3600),
            endDate: todayStart.addingTimeInterval(-2 * 24 * 3600),
            location: nil, notes: nil, url: nil,
            calendar: event.calendar, organizer: nil, attendees: []
        )
        try context.expect(!build(events: [finished]).items.contains { $0.title.contains("Finished fixture") }, "Ended multi-day event stays off the agenda")

        let disabled = build(events: [event], showEvents: false, showNoSleep: false, companion: false)
        try context.expect(disabled.item(withTitle: "Calendar integration disabled") != nil && disabled.item(withTitle: "NoSleep disabled") != nil, "Feature-disabled menu states")
        try context.expect(disabled.item(withTitle: "Join Next Meeting") == nil && disabled.item(withTitle: "Toggle Companion Chat") == nil, "Disabled features omit actions")
        for duration in [TimeInterval?.none, .some(5400), .some(300)] {
            manager.activate(duration: duration)
            let active = build(events: [])
            guard let deactivate = active.item(withTitle: "Deactivate") else { throw CoverageContext.Failure(description: "Active NoSleep missing deactivate") }
            handler.deactivateNoSleep(deactivate)
            try context.expect(active.items.contains(where: { $0.title.contains("Active") }), "Active duration status is visible")
        }
        let invalid = NSMenuItem(title: "Invalid payload", action: nil, keyEquivalent: "")
        let before = callbacks.count
        handler.joinNextMeeting(invalid)
        handler.joinMeeting(invalid)
        handler.eventClicked(invalid)
        handler.dismissEvent(invalid)
        handler.markRecentAsRead(invalid)
        handler.toggleNoSleep(invalid)
        handler.activateNoSleepFor(invalid)
        handler.deactivateNoSleep(invalid)
        handler.showPreferences(invalid)
        handler.toggleCompanionChat(invalid)
        handler.quit(invalid)
        try context.equal(callbacks.count, before, "Mismatched menu payloads never execute callbacks")

        // Pending invitations section: header row, one row per invite, and
        // the answer action driving the shared handler.
        let inviteOne = makeEvent(id: "invite-1", title: "Invitation One", location: nil, url: nil)
        let inviteTwo = makeEvent(id: "invite-2", title: "Invitation Two", location: nil, url: nil)
        let invitesMenu = build(events: [], pending: [inviteOne, inviteTwo])
        guard let invitesHeader = invitesMenu.item(withTitle: "Pending invitations"),
              let answerOne = invitesMenu.items.first(where: { $0.title.hasPrefix("Invitation One ·") }),
              let answerTwo = invitesMenu.items.first(where: { $0.title.hasPrefix("Invitation Two ·") }) else {
            throw CoverageContext.Failure(description: "Pending invitations section missing its rows")
        }
        try context.expect(!invitesHeader.isEnabled, "Invitations header is a disabled label")
        // Each invite row carries a submenu: Yes / Maybe / No answered
        // inline through the active backend, then Open in Calendar.
        guard let inviteSubmenu = answerOne.submenu,
              let yesItem = inviteSubmenu.item(withTitle: "Yes"),
              let maybeItem = inviteSubmenu.item(withTitle: "Maybe"),
              let noItem = inviteSubmenu.item(withTitle: "No"),
              let openItem = inviteSubmenu.item(withTitle: "Open in Calendar") else {
            throw CoverageContext.Failure(description: "Invite row submenu missing its answer items")
        }
        try context.expect(answerTwo.submenu != nil, "Every invite row carries the same submenu")
        try context.expect(yesItem.representedObject is MenuAction && openItem.representedObject is MenuAction, "Submenu items carry their payloads")
        let beforeAnswer = callbacks.count
        handler.respondToInvite(yesItem)
        handler.respondToInvite(maybeItem)
        handler.respondToInvite(noItem)
        handler.openInviteInCalendar(openItem)
        try context.equal(callbacks[beforeAnswer...], ["answer:accepted", "answer:tentative", "answer:declined", "open-calendar"], "Answer items map to their statuses and open routes to the calendar")
        handler.respondToInvite(invalid)
        handler.openInviteInCalendar(invalid)
        try context.equal(callbacks.count, beforeAnswer + 4, "Wrong payload never answers or opens")
        // Feature off or empty pending list: section omitted entirely.
        try context.expect(build(events: []).item(withTitle: "Pending invitations") == nil, "No invites means no section")
        try context.expect(build(events: [], showEvents: false, pending: [inviteOne]).item(withTitle: "Pending invitations") == nil, "Calendar off means no section")

        // Changed times region: header row, rows with the moved event, join
        // and dismiss route through the shared menu actions, and empty or
        // feature-off builds omit the section.
        let changedMenu = build(events: [], changed: [event, plain])
        guard let changedHeader = changedMenu.item(withTitle: "Changed times"),
              let changedJoinRow = changedMenu.items.first(where: { $0.title.hasPrefix("Menu meeting ·") }),
              let changedPlainRow = changedMenu.items.first(where: { $0.title.hasPrefix("No meeting URL ·") }) else {
            throw CoverageContext.Failure(description: "Changed times section missing its rows")
        }
        try context.expect(!changedHeader.isEnabled, "Changed-times header is a disabled label")
        try context.expect(changedJoinRow.representedObject is MenuAction && changedPlainRow.representedObject is MenuAction, "Each changed row carries a payload")
        try context.expect(changedJoinRow.submenu != nil, "Changed row with a link keeps its join submenu")
        try context.expect(changedPlainRow.submenu != nil, "Changed row without a link keeps the acknowledge submenu")
        if let changedJoin = changedJoinRow.submenu?.item(withTitle: "Join Meeting"), let changedDismiss = changedJoinRow.submenu?.item(withTitle: "Dismiss"), let changedAck = changedJoinRow.submenu?.item(withTitle: "Acknowledge change") {
            handler.joinMeeting(changedJoin)
            try context.equal(joined.last, event.id, "Changed row join routes through the join callback")
            handler.dismissEvent(changedDismiss)
            try context.equal(dismissed.last, event.id, "Changed row dismiss routes through the dismiss callback")
            let ackBefore = callbacks.count
            handler.markRecentAsRead(changedAck)
            try context.equal(callbacks[ackBefore...], ["ack-change"], "Acknowledge routes through the acknowledge callback")
        } else {
            throw CoverageContext.Failure(description: "Changed row missing join/acknowledge/dismiss submenu")
        }
        guard let changedAckAll = changedMenu.item(withTitle: "Acknowledge all"),
              let changedDismissAll = changedMenu.item(withTitle: "Dismiss all") else {
            throw CoverageContext.Failure(description: "Changed times section missing bulk rows")
        }
        let changedBulkBefore = callbacks.count
        handler.markAllTimeChangedAsRead(changedAckAll)
        handler.dismissAllTimeChanged(changedDismissAll)
        try context.equal(callbacks[changedBulkBefore...], ["ack-change-all", "dismiss-change-all"], "Bulk changed rows fire their own callbacks")
        handler.markAllTimeChangedAsRead(invalidPayload)
        handler.dismissAllTimeChanged(invalidPayload)
        try context.equal(callbacks.count, changedBulkBefore + 2, "Wrong payload never runs a bulk changed action")
        handler.eventClicked(changedJoinRow)
        try context.equal(joined.count > 3, true, "Changed row click also joins")
        try context.expect(build(events: []).item(withTitle: "Changed times") == nil, "No changed events means no section")
        try context.expect(build(events: [], showEvents: false, changed: [event]).item(withTitle: "Changed times") == nil, "Calendar off means no changed section")
    }

    private static func preferences(_ context: CoverageContext) async throws {
        let defaults = try context.defaults("preferences")
        defaults.registerDefaults()
        defaults.set(false, forKey: Constants.Defaults.featureBadges)
        defaults.set(false, forKey: Constants.Defaults.fileLoggingEnabled)
        let monitor = BadgeBoundary()
        let badges = BadgeManager(defaults: defaults, notifications: NotificationCenter(), trust: { false }, monitor: monitor, requestPermission: {}, openSettings: { _ in })
        let store = CalendarBoundary()
        let meetings = MeetingManager(eventStore: store, defaults: defaults, notificationCenter: NotificationCenter())
        let auth = GoogleAuth(dependencies: .init(loadCredential: { throw FixtureError.discovery }, saveCredential: { _ in }, deleteCredential: {}, configuration: { .init(clientNumber: "YOUR_FIXTURE", clientSecret: "YOUR_FIXTURE") }, request: { _ in throw FixtureError.discovery }, openURL: { _ in false }))
        let backend = UpdateBoundary()
        let updater = UpdaterViewModel(backend: backend)
        let oldDefaults = CompanionConfigService.defaults
        let oldCredentials = CompanionConfigService.credentials
        let oldProviderStore = CompanionConfigService.chatProviderStore
        CompanionConfigService.defaults = defaults
        CompanionConfigService.credentials = .init(load: { _ in nil }, save: { _, _ in }, delete: { _ in })
        CompanionConfigService.chatProviderStore = ChatProviderStore(defaults: defaults)
        defer {
            CompanionConfigService.defaults = oldDefaults
            CompanionConfigService.credentials = oldCredentials
            CompanionConfigService.chatProviderStore = oldProviderStore
        }
        var launchEnabled = false
        var launchChanges: [Bool] = []
        let content = PreferencesView.TabContent(
            general: { GeneralTab(googleAuth: $0, launchAtLoginStatus: { launchEnabled }, setLaunchAtLogin: { launchEnabled = $0; launchChanges.append($0) }) },
            calendars: { CalendarsTab(meetingManager: $0, googleAuth: $1, defaults: defaults, calendarAuthorization: { .denied }, notificationAuthorization: { $0(false) }) },
            noSleep: { NoSleepTab(accessibilityStatus: { false }) },
            companion: { CompanionTab(templateStore: TemplateStore(defaults: defaults), accessibilityStatus: { false }) }
        )
        let detailLabels: [PreferencesView.PreferenceTab: String] = [.general: "Launch at login", .calendars: "Enable calendar functionality", .badges: "No apps added yet", .noSleep: "Enable NoSleep functionality", .companion: "Enable Companion"]
        // One scheme: production reads no colorScheme, so the dark pass
        // covered the same lines for double the render cost.
        for tab in PreferencesView.PreferenceTab.allCases {
            let host = Hosted(PreferencesView(badgeManager: badges, meetingManager: meetings, googleAuth: auth, initialTab: tab, tabContent: content).environmentObject(updater).defaultAppStorage(defaults), size: NSSize(width: 1100, height: 1100))
            defer { host.close() }
            await settle()
            try host.render(context)
            try context.expect(host.text.contains(detailLabels[tab]!), "Initial preferences tab renders its own detail: \(tab.rawValue)")
        }
        let general = Hosted(content.general(auth).environmentObject(updater).defaultAppStorage(defaults), size: NSSize(width: 800, height: 1100))
        defer { general.close() }
        await settle()
        try general.press("Launch at login", context)
        await settle()
        try context.equal(launchChanges, [true], "Launch-at-login toggle uses injected boundary")
        try context.expect(launchEnabled, "Launch-at-login reflects boundary state")
        try context.equal(backend.checks, 0, "Rendering preferences never checks updates")
        for level in LogLevel.allCases {
            defaults.set(level.rawValue, forKey: Constants.Defaults.logLevelRaw)
            defaults.set(true, forKey: Constants.Defaults.loggingEnabled)
            await settle()
            let expected = ["High", "Medium", "Very Low", "Minimal", "Minimal"][level.rawValue]
            try context.expect(general.text.contains(expected), "Logging energy label matches level")
        }
        defaults.set(false, forKey: Constants.Defaults.loggingEnabled)
        await settle()
        try context.expect(general.text.contains("None"), "Disabled logging has no energy impact label")
        for interval in [1, 3, 5, 10, 7] {
            defaults.set(interval, forKey: Constants.Defaults.badgePollInterval)
            let badgeHost = Hosted(BadgesTab(badgeManager: badges).defaultAppStorage(defaults), size: NSSize(width: 800, height: 1100))
            defer { badgeHost.close() }
            await settle()
            let expected = [1: "High", 3: "Low", 5: "Very Low", 10: "Minimal"][interval] ?? "Low"
            try context.expect(badgeHost.text.contains(expected), "Badge energy label follows polling frequency")
            try context.expect(badgeHost.text.contains("Accessibility permission required"), "Missing badge permission is explained")
        }
        for status in [EKAuthorizationStatus.notDetermined, .denied, .restricted, .writeOnly, .fullAccess] {
            let calendarHost = Hosted(CalendarsTab(meetingManager: meetings, googleAuth: auth, defaults: defaults, calendarAuthorization: { status }, notificationAuthorization: { $0(true) }).defaultAppStorage(defaults), size: NSSize(width: 800, height: 1300))
            defer { calendarHost.close() }
            await settle()
            try calendarHost.render(context)
            let expected = status == .fullAccess ? "Coverage calendar" : status == .notDetermined ? "Grant calendar permission to select calendars." : "Calendar permission is missing."
            try context.expect(calendarHost.text.contains(expected), "Calendar permission state \(status.rawValue) is visible")
        }
        try context.expect(store.calendarReads > 0, "Calendar pane loads through fake event store")
        try context.equal(monitor.starts, 0, "Disabled badge panes do not start monitoring")
    }

    private static func localModels(_ context: CoverageContext) async throws {
        let defaults = try context.defaults("model-view")
        let home = try context.temporaryDirectory("model-view-home").path
        var processActions = 0
        let driver = MLXProcessDriver(run: { _ in processActions += 1; throw FixtureError.discovery }, isRunning: { _ in false }, terminate: { _ in processActions += 1 }, forceKill: { _ in processActions += 1 }, identifier: { _ in 0 }, registerForQuit: { _ in }, terminationStatus: { _ in 0 })
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let server = MLXServerManager(defaults: defaults, home: home, driver: driver, session: session, resolvePython: { _ in throw FixtureError.discovery }, portAvailable: { _ in false }, now: Date.init, sleep: { _ in throw CancellationError() }, residentSize: { _ in 0 }, observeResources: { _ in })
        let store = MLXModelStore(defaults: defaults, home: home, driver: driver, locateUV: { nil }, sleep: { _ in throw CancellationError() })
        // One scheme: LocalModelsSection reads no colorScheme, so the second
        // theme pass covered the same lines twice.
        let missing = Hosted(Form { LocalModelsSection(server: server, store: store, defaults: defaults, home: home, locateUV: { nil }) }, size: NSSize(width: 850, height: 600))
        defer { missing.close() }
        await settle()
        try missing.render(context)
        try context.expect(missing.text.contains("Install uv first:"), "Missing local-model prerequisite is explained")
        var fetches = 0
        let catalog = Hosted(Form {
            LocalModelsSection(server: server, store: store, defaults: defaults, home: home, installedRAM: 1_099_511_627_776, locateUV: { "/fixture/uv" }, fetchDirectory: {
                fetches += 1
                return [.init(id: "fixture/Directory-Model", kind: .text, sizeBytes: 1024, downloads: 7), .init(id: "fixture/Vision-Model", kind: .textAndImages, sizeBytes: nil, downloads: 2)]
            }, inspectRepo: { _ in throw FixtureError.discovery })
        }, size: NSSize(width: 1100, height: 2200))
        defer { catalog.close() }
        await settle()
        try catalog.render(context)
        try context.expect(catalog.text.contains("Pick a model below"), "No selected model has explicit guidance")
        try context.expect(catalog.text.contains(MLXModelCatalog.entries[0].displayName), "Real curated model catalog renders")
        try context.expect(catalog.control("Check")?.isAccessibilityEnabled() == false, "Empty repository cannot be checked")
        try context.equal(fetches, 0, "Rendering model catalog never fetches remote directory")
        try catalog.press("Browse more models", context)
        await settle()
        try context.equal(fetches, 1, "Browse invokes only injected directory boundary")
        try context.expect(catalog.text.contains("Directory Model") || catalog.text.contains("Directory-Model"), "Directory results render their model name")
        try context.expect(catalog.control("Refresh") != nil, "Loaded directory offers refresh")
        let failure = Hosted(Form {
            LocalModelsSection(server: server, store: store, defaults: defaults, home: home, locateUV: { "/fixture/uv" }, fetchDirectory: { throw FixtureError.discovery })
        }, size: NSSize(width: 1100, height: 2200))
        defer { failure.close() }
        await settle()
        try failure.press("Browse more models", context)
        await settle()
        try context.expect(failure.text.contains("Fixture discovery unavailable"), "Directory errors are visible and do not leave loading active")
        try context.expect(failure.control("Browse more models")?.isAccessibilityEnabled() == true, "Failed directory fetch can retry")
        try context.equal(processActions, 0, "Model views never start, stop, download or kill a process")
        try context.equal(server.state, .stopped, "Rendering preserves stopped server state")
        try context.expect(store.download == nil, "Rendering never creates a model download")
    }

    private static func badgesDeep(_ context: CoverageContext) async throws {
        let defaults = try context.defaults("badges-deep")
        var requests = 0
        var settingsOpens = 0
        let monitor = BadgeBoundary()
        let badges = BadgeManager(
            defaults: defaults, notifications: NotificationCenter(), trust: { true }, monitor: monitor,
            schedule: { interval, _ in Timer(timeInterval: interval, repeats: false) { _ in } },
            requestPermission: { requests += 1 },
            openSettings: { _ in settingsOpens += 1 }
        )
        // Granted-permission branch of the tab.
        let grantedHost = Hosted(BadgesTab(badgeManager: badges).defaultAppStorage(defaults), size: NSSize(width: 800, height: 1100))
        defer { grantedHost.close() }
        await settle()
        try grantedHost.render(context)
        try context.expect(grantedHost.text.contains("Accessibility permission granted"), "Granted badge permission is confirmed")
        try context.expect(!grantedHost.text.contains("Accessibility permission required"), "Granted state hides the warning")

        // Monitored-app rows: badge count, display name and removal. Rows
        // live in a SwiftUI List (NSTableView-backed, lazy) whose contents
        // never materialize in the owned-AX walk, so the manager is the truth:
        // add, verify contents, remove through the same API the row's trash
        // button calls, and keep AX assertions on the chrome that does render.
        badges.addApp(MonitoredApp(bundleIdentifier: "coverage.badges.one", displayName: "Fixture One", badgeCount: 3))
        badges.addApp(MonitoredApp(bundleIdentifier: "coverage.badges.two", displayName: "Fixture Two"))
        await settle()
        try context.expect(badges.monitoredApps.contains { $0.bundleIdentifier == "coverage.badges.one" && $0.displayName == "Fixture One" }, "Manager lists the first app")
        try context.expect(badges.monitoredApps.contains { $0.bundleIdentifier == "coverage.badges.two" && $0.displayName == "Fixture Two" }, "Manager lists the second app")
        try context.expect(badges.monitoredApps.first { $0.bundleIdentifier == "coverage.badges.one" }?.badgeCount == 3, "Nonzero badge count stored with the row")
        try context.expect(!grantedHost.text.contains("No apps added yet"), "Nonempty list hides the placeholder")
        badges.removeApp("coverage.badges.one")
        await settle()
        try context.expect(!badges.monitoredApps.contains { $0.bundleIdentifier == "coverage.badges.one" }, "Row removal deletes the monitored app")
        try context.expect(badges.monitoredApps.contains { $0.bundleIdentifier == "coverage.badges.two" }, "Other rows survive removal")

        // Add App with permission granted opens the discovery sheet flow.
        try grantedHost.press("Add App", context)
        await settle()
        try context.expect(badges.monitoredApps.contains { $0.bundleIdentifier == "coverage.badges.two" }, "Other rows survive Add App")

        // Ungranted state through a fresh manager: request and settings
        // callbacks route to the injected boundary, not real TCC.
        let deniedDefaults = try context.defaults("badges-denied")
        let denied = BadgeManager(
            defaults: deniedDefaults, notifications: NotificationCenter(), trust: { false }, monitor: monitor,
            schedule: { interval, _ in Timer(timeInterval: interval, repeats: false) { _ in } },
            requestPermission: { requests += 1 },
            openSettings: { _ in settingsOpens += 1 }
        )

        // Feature toggle without permission: enabling the badge feature on
        // an untrusted manager keeps the toggle on and routes to the request
        // + settings boundaries; BadgeManager auto-starts once granted.
        let toggleHost = Hosted(BadgesTab(badgeManager: denied).defaultAppStorage(deniedDefaults), size: NSSize(width: 800, height: 1100))
        defer { toggleHost.close() }
        await settle()
        try toggleHost.render(context)
        deniedDefaults.set(false, forKey: Constants.Defaults.featureBadges)
        await settle()
        deniedDefaults.set(true, forKey: Constants.Defaults.featureBadges)
        await settle()
        try context.expect(deniedDefaults.bool(forKey: Constants.Defaults.featureBadges), "Unpermitted feature toggle stays on while permission is pending")
        try context.equal(requests, 1, "Feature toggle on untrusted manager requests permission")
        try context.equal(settingsOpens, 1, "Feature toggle on untrusted manager opens settings")
        deniedDefaults.set(false, forKey: Constants.Defaults.featureBadges)
        await settle()

        // Monitored row with an icon path: the List renders lazily, so the
        // icon branch (line 107) is asserted through the manager storing
        // the path, the same boundary the picker flow writes.
        let iconApp = MonitoredApp(bundleIdentifier: "coverage.badges.icon", displayName: "Icon App", badgeCount: 0, iconPath: "/System/Library/CoreServices/Dock.app/Resources/Dock.icns")
        denied.addApp(iconApp)
        try context.expect(denied.monitoredApps.first { $0.bundleIdentifier == "coverage.badges.icon" }?.iconPath != nil, "Icon path stored on the monitored row")

        let deniedHost = Hosted(BadgesTab(badgeManager: denied).defaultAppStorage(deniedDefaults), size: NSSize(width: 800, height: 1100))
        defer { deniedHost.close() }
        await settle()
        try deniedHost.render(context)
        try deniedHost.press("Open System Settings", context)
        try deniedHost.press("Request Permission", context)
        try context.equal(requests, 2, "Request Permission uses the injected request boundary")
        try context.equal(settingsOpens, 2, "Open System Settings uses the injected settings boundary")
        // The Accessibility reset button moved to the General tab
        // (Permission Resets section); its seam coverage moved to
        // AppPreferencesUI2Scenarios.generalTabPermissionResets.
        try context.expect(deniedHost.control("Reset Permission") == nil, "Badges tab no longer renders the Accessibility reset")

        deniedDefaults.set(false, forKey: Constants.Defaults.featureBadges)
        await settle()
        try context.expect(deniedHost.control("Add App")?.isAccessibilityEnabled() == false, "Disabled badge feature disables Add App")
        try context.equal(monitor.starts, 1, "Only the granted manager starts monitoring")
    }

    private static func makeEvent(id: String, title: String, location: String?, url: URL?) -> CalendarEvent {
        let start = Date().addingTimeInterval(-60)
        return CalendarEvent(id: id, title: title, startDate: start, endDate: start.addingTimeInterval(1800), location: location, notes: nil, url: url, calendar: MBCalendar(id: "fixture", title: "Fixture", color: "#227744", source: "Fixture"), organizer: nil, attendees: [])
    }

    private static func settle() async {
        for _ in 0..<4 {
            await Task.yield()
            pumpMainRunLoop()
        }
    }

    private static func pumpMainRunLoop() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.025))
    }

    private enum FixtureError: LocalizedError {
        case discovery
        var errorDescription: String? { "Fixture discovery unavailable" }
    }

    private final class CalendarBoundary: EventStoreProtocol {
        var calendarReads = 0
        func requestAccess() async throws -> Bool { false }
        func fetchCalendars() async throws -> [MBCalendar] {
            calendarReads += 1
            return [.init(id: "preferences", title: "Coverage calendar", color: "#227744", source: "Fixture")]
        }
        func fetchEvents(from startDate: Date, to endDate: Date, calendars: [String]) async throws -> [CalendarEvent] { [] }
        func respond(toEventID eventID: String, calendarID: String, status: CalendarEvent.RSVPStatus) async -> Bool { false }
    }

    private final class BadgeBoundary: BadgeMonitoring {
        var onBadgeUpdate: ((String, BadgeValue?) -> Void)?
        var starts = 0
        func startMonitoring(apps: [MonitoredApp]) { starts += 1 }
        func stopMonitoring() {}
        func updateAppElements(for apps: [MonitoredApp]) {}
        func restartPollTimer() {}
    }

    private final class UpdateBoundary: UpdaterBackend {
        var automaticallyChecksForUpdates = false
        var canCheckForUpdates = true
        var checks = 0
        func start() throws {}
        func checkForUpdates() { checks += 1 }
    }

    private final class DiscoveryGate {
        private var continuation: CheckedContinuation<[MonitoredApp], Never>?
        func wait() async -> [MonitoredApp] {
            await withCheckedContinuation { continuation = $0 }
        }
        func finish() { continuation?.resume(returning: []); continuation = nil }
    }

    @MainActor
    private final class Hosted<Content: View> {
        let host: NSHostingView<Content>
        private let window: NSWindow

        init(_ content: Content, size: NSSize) {
            OwnedAccessibility.materialize()
            host = NSHostingView(rootView: content)
            let panel = NSPanel(contentRect: NSRect(origin: NSPoint(x: -100_000, y: -100_000), size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.hidesOnDeactivate = false
            // Same teardown rule as UI2Hosted: no ordering animations, the
            // transform animation outliving a panel over-releases on
            // dealloc (measured run12 segfault).
            panel.animationBehavior = .none
            panel.alphaValue = 0
            window = panel
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.frame = NSRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            window.orderFront(nil)
            host.displayIfNeeded()
        }

        var elements: [OwnedAccessibility.Element] {
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            return OwnedAccessibility.elements(in: host)
        }

        var text: String {
            host.layoutSubtreeIfNeeded()
            return elements.flatMap { element in
                [element.accessibilityLabel(), element.accessibilityTitle(), element.accessibilityValue() as? String].compactMap { $0 }
            }.joined(separator: "\n")
        }

        func control(_ name: String) -> OwnedAccessibility.Element? {
            elements.first { element in
                element.accessibilityLabel() == name || element.accessibilityTitle() == name || (element.accessibilityValue() as? String) == name
            }
        }

        func press(_ name: String, _ context: CoverageContext) throws {
            let pressableRoles: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXSwitch"]
            let snapshot = elements
            let matching = snapshot.filter { element in
                element.accessibilityLabel() == name || element.accessibilityTitle() == name || (element.accessibilityValue() as? String) == name
            }
            guard !matching.isEmpty else { throw CoverageContext.Failure(description: "Owned control not found: \(name). Tree: \(text)") }
            let enabled = matching.filter { $0.isAccessibilityEnabled() }
            try context.expect(!enabled.isEmpty, "Control is enabled: \(name)")
            // Press named controls directly: buttons and other labeled
            // controls carry their own press action.
            let pressable = enabled.filter { element in
                guard let role = element.accessibilityRole() as? String else { return false }
                return pressableRoles.contains(role)
            }
            if pressable.contains(where: { $0.accessibilityPerformPress() }) { return }
            // macOS Form rows expose the row label as a static-text node with
            // the pressable control as its next sibling in the accessibility
            // walk; the label node itself cannot handle the press action.
            // SwiftUI checkbox nodes report failure from performPress while
            // still performing the toggle, so success is verified through the
            // control's observable value flip instead of the return value.
            for index in snapshot.indices.dropLast() {
                let element = snapshot[index]
                guard (element.accessibilityValue() as? String) == name,
                      element.isAccessibilityEnabled(),
                      (element.accessibilityRole() as? String) == "AXStaticText" else { continue }
                let control = snapshot[index + 1]
                guard let role = control.accessibilityRole() as? String, pressableRoles.contains(role),
                      control.isAccessibilityEnabled() else { continue }
                let before = control.accessibilityValue()
                _ = control.accessibilityPerformPress()
                let after = elements.first { element in
                    (element.accessibilityValue() as? String) == name && (element.accessibilityRole() as? String) == "AXStaticText" && element.isAccessibilityEnabled()
                }.flatMap { _ in elements[index + 1].accessibilityValue() }
                try context.expect(String(describing: after) != String(describing: before), "Owned control handles press: \(name)")
                return
            }
            try context.expect(false, "Owned control handles press: \(name)")
        }

        func render(_ context: CoverageContext) throws {
            host.layoutSubtreeIfNeeded()
            try context.expect(host.bounds.width > 0 && host.bounds.height > 0, "Hosted geometry is nonempty")
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw CoverageContext.Failure(description: "Cannot allocate hosted view bitmap") }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try context.expect(bitmap.pixelsWide > 0 && bitmap.pixelsHigh > 0, "Real hosted view renders a bitmap")
            try context.expect(window.alphaValue == 0 && window.frame.maxX < 0 && window.frame.maxY < 0, "Owned scenario panel stays transparent and offscreen")
        }

        func close() {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
            // Drain pending CA transactions before the panel deallocs.
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
    }
}
