import AppKit
import BusinessBarCore
import EventKit
import KeyboardShortcuts
import os.log
import SwiftUI
import UserNotifications

struct CalendarsTab: View {
    @ObservedObject var meetingManager: MeetingManager
    @ObservedObject var googleAuth: GoogleAuth

    @State private var selectedCalendarIDs: Set<String> = []
    @State private var calendarAuthStatus: EKAuthorizationStatus
    private let calendarAuthorization: () -> EKAuthorizationStatus
    private let notificationAuthorization: (@escaping (Bool) -> Void) -> Void
    private let openSettingsURL: (URL) -> Void
    private let notificationCenterAuthorizationStatus: (@escaping (UNAuthorizationStatus) -> Void) -> Void
    private let notificationCenterRequestAuthorization: (@escaping (Bool) -> Void) -> Void
    /// Seamed Google credential configuration: the coverage binary runs
    /// without bundled credentials.json, so the real check is false there
    /// and the Google sign-in branch stays unreachable without it.
    private let googleConfigured: () -> Bool
    /// Seamed runtime-bundle flag: the coverage fixture runs as a bare
    /// executable, so the real check is false there and the notification
    /// request switch stays unreachable without it.
    private let isRuntimeBundlePresent: Bool
    private let defaults: UserDefaults
    private var recentEventsLimit: Int {
        let value = defaults.integer(forKey: Constants.Defaults.recentEventsLimit)
        return value > 0 ? value : Constants.DefaultValues.recentEventsLimit
    }
    private var recentEventsWindowDays: Int {
        if let value = defaults.object(forKey: Constants.Defaults.recentEventsWindowDays) as? Int {
            return value
        }
        return Constants.DefaultValues.recentEventsWindowDays
    }
    private var fetchHorizonDays: Int {
        if let value = defaults.object(forKey: Constants.Defaults.fetchHorizonDays) as? Int {
            return value
        }
        return Constants.DefaultValues.fetchHorizonDays
    }
    @State private var notificationsAuthorized = false
    /// Confirmation-toggle enable waiting for the system authorization
    /// answer: requestNotificationAccess completes it once the status lands.
    @State private var pendingConfirmationAssign: ((Bool) -> Void)?
    @State private var isRequestingAccess = false

    @AppStorage(Constants.Defaults.featureCalendar) private var featureCalendarEnabled = true
    @AppStorage(Constants.Defaults.notificationMinutesBefore) private var notificationMinutes = Constants.DefaultValues.notificationMinutesBefore
    @AppStorage(Constants.Defaults.endOfEventNotification) private var endOfEventNotification = false
    @AppStorage(Constants.Defaults.calendarProvider) private var calendarProvider = CalendarProvider.eventKit.rawValue
    @AppStorage(Constants.Defaults.meetingTitleMaxLength) private var titleMaxLength = Constants.DefaultValues.meetingTitleMaxLength
    @AppStorage(Constants.Defaults.timeFormat) private var timeFormat = "relative"
    @AppStorage(Constants.Defaults.timeRoundingThreshold) private var timeRoundingThreshold = Constants.DefaultValues.timeRoundingThreshold
    @AppStorage(Constants.Defaults.showTomorrowEvents) private var showTomorrowEvents = true {
        didSet { notifyPreferencesChanged() }
    }
    @AppStorage(Constants.Defaults.showDeclinedEvents) private var showDeclinedEvents = false {
        didSet { notifyPreferencesChanged() }
    }
    @AppStorage(Constants.Defaults.featureNotifications) private var meetingNotificationsEnabled = true {
        didSet { notifyPreferencesChanged() }
    }
    @AppStorage(Constants.Defaults.notifyNewEvents) private var notifyNewEvents = false {
        didSet { notifyPreferencesChanged() }
    }
    @AppStorage(Constants.Defaults.notifyPendingInvites) private var notifyPendingInvites = false {
        didSet { notifyPreferencesChanged() }
    }
    @AppStorage(Constants.Defaults.notifyEventTimeChanges) private var notifyEventTimeChanges = false {
        didSet { notifyPreferencesChanged() }
    }

    init(
        meetingManager: MeetingManager,
        googleAuth: GoogleAuth,
        defaults: UserDefaults = .standard,
        calendarAuthorization: @escaping () -> EKAuthorizationStatus = { EKEventStore.authorizationStatus(for: .event) },
        notificationAuthorization: @escaping (@escaping (Bool) -> Void) -> Void = { receive in
            guard RuntimeBundle.isPresent else { receive(false); return }
            UNUserNotificationCenter.current().getNotificationSettings { settings in
                let granted = [.authorized, .provisional].contains(settings.authorizationStatus)
                Task { @MainActor in receive(granted) }
            }
        },
        openSettingsURL: @escaping (URL) -> Void = { url in
            NSWorkspace.shared.open(url)
        },
        notificationCenterAuthorizationStatus: @escaping (@escaping (UNAuthorizationStatus) -> Void) -> Void = { receive in
            UNUserNotificationCenter.current().getNotificationSettings { settings in
                receive(settings.authorizationStatus)
            }
        },
        notificationCenterRequestAuthorization: @escaping (@escaping (Bool) -> Void) -> Void = { receive in
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                receive(granted)
            }
        },
        isRuntimeBundlePresent: Bool = RuntimeBundle.isPresent,
        googleConfigured: @escaping () -> Bool = { GoogleAuthConfig.isConfigured }
    ) {
        self.meetingManager = meetingManager
        self.googleAuth = googleAuth
        self.defaults = defaults
        self.calendarAuthorization = calendarAuthorization
        self.notificationAuthorization = notificationAuthorization
        self.openSettingsURL = openSettingsURL
        self.notificationCenterAuthorizationStatus = notificationCenterAuthorizationStatus
        self.notificationCenterRequestAuthorization = notificationCenterRequestAuthorization
        self.isRuntimeBundlePresent = isRuntimeBundlePresent
        self.googleConfigured = googleConfigured
        _calendarAuthStatus = State(initialValue: calendarAuthorization())
    }

    private var hasMacCalendarPermission: Bool {
        calendarAuthStatus == .fullAccess
    }

    private var canEnableCalendarFeature: Bool {
        if calendarProvider == CalendarProvider.eventKit.rawValue {
            return hasMacCalendarPermission
        }
        return googleConfigured() && googleAuth.isAuthenticated
    }

    private var canEditCalendarConfig: Bool {
        featureCalendarEnabled && canEnableCalendarFeature
    }

    var body: some View {
        Form {
            Section("Calendar Feature") {
                Toggle("Enable calendar functionality", isOn: Binding(
                    get: { featureCalendarEnabled },
                    set: { setCalendarFeatureEnabled($0) }
                ))
                Text("This kill-switch controls event fetching, menu rendering, joins, and scheduling.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("Permissions") {
                Picker("Provider", selection: $calendarProvider) {
                    Text("macOS Calendar").tag(CalendarProvider.eventKit.rawValue)
                    Text("Google Calendar").tag(CalendarProvider.google.rawValue)
                }
                .pickerStyle(.radioGroup)

                if calendarProvider == CalendarProvider.eventKit.rawValue {
                    permissionStatusRow(
                        granted: hasMacCalendarPermission,
                        grantedText: "Calendar permission granted",
                        missingText: "Calendar permission required"
                    )

                    HStack(spacing: 8) {
                        Button(isRequestingAccess ? "Requesting…" : "Grant Permission") {
                            grantCalendarAccess()
                        }
                        .disabled(isRequestingAccess)
                        .buttonStyle(.borderedProminent)

                        Button("Open System Settings") {
                            openCalendarPrivacySettings()
                        }
                        .buttonStyle(.bordered)
                    }
                } else {
                    if !googleConfigured() {
                        Text("Google OAuth is not configured. Configure credentials in GoogleAuth.swift.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else if googleAuth.isAuthenticated {
                        if let email = googleAuth.userEmail {
                            Text("Signed in as \(email)")
                                .foregroundColor(.secondary)
                        } else {
                            Text("Google Calendar connected")
                                .foregroundColor(.secondary)
                        }
                    } else {
                        Button("Grant Permission (Sign in with Google)") {
                            Task { await signInWithGoogle() }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }

                Divider()

                permissionStatusRow(
                    granted: notificationsAuthorized,
                    grantedText: "Notification permission granted",
                    missingText: "Notification permission required for reminders"
                )

                HStack(spacing: 8) {
                    Button("Grant Notification Permission") {
                        requestNotificationAccess()
                    }
                    .buttonStyle(.borderedProminent)

                    Button("Open Notification Settings") {
                        openNotificationSettings()
                    }
                    .buttonStyle(.bordered)
                }
            }

            Section("Calendar Selection") {
                if calendarProvider == CalendarProvider.google.rawValue {
                    Text("Google provider selected. Calendar account setup is managed by your Google sign-in.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    switch calendarAuthStatus {
                    case .notDetermined:
                        Text("Grant calendar permission to select calendars.")
                            .foregroundColor(.secondary)
                    case .fullAccess:
                        if meetingManager.calendars.isEmpty {
                            HStack {
                                ProgressView().controlSize(.small)
                                Text("Loading calendars…").foregroundColor(.secondary)
                            }
                        } else {
                            calendarList
                        }
                    case .restricted, .denied, .writeOnly:
                        Text("Calendar permission is missing.")
                            .foregroundColor(.secondary)
                    @unknown default:
                        EmptyView()
                    }
                }
            }
            .disabled(!canEditCalendarConfig)

            Section("Meeting Display") {
                Toggle("Show tomorrow's events", isOn: $showTomorrowEvents)
                Toggle("Show declined events", isOn: $showDeclinedEvents)

                Picker("Fetch events up to:", selection: Binding(
                    get: { fetchHorizonDays },
                    set: { setFetchHorizonDays($0) }
                )) {
                    Text("7 days").tag(7)
                    Text("14 days").tag(14)
                    Text("30 days").tag(30)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 220)

                Text("Refreshes fetch every event from today up to this horizon, so recently-added rows, time-change flags, and notifications cover events on any future day, not just today.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .disabled(!canEditCalendarConfig)

            Section("Status Bar Text") {
                VStack(alignment: .leading) {
                    Text("Meeting title max length:")
                    HStack {
                        Slider(value: Binding(
                            get: { Double(titleMaxLength) },
                            set: { titleMaxLength = Int($0) }
                        ), in: 10...50, step: 1)
                        Text("\(titleMaxLength) characters")
                            .foregroundColor(.secondary)
                            .frame(width: 100, alignment: .leading)
                    }
                }
                .onChange(of: titleMaxLength) { _, _ in notifyPreferencesChanged() }

                Picker("Event time format:", selection: $timeFormat) {
                    Text("Relative (\"in 12m\" / \"(ends 25m)\")").tag("relative")
                    Text("Absolute (\"(10:00-10:30)\")").tag("absolute")
                }
                .pickerStyle(.radioGroup)
                .onChange(of: timeFormat) { _, _ in notifyPreferencesChanged() }

                if timeFormat == "relative" {
                    VStack(alignment: .leading) {
                        Text("Time rounding threshold:")
                        HStack {
                            Slider(value: Binding(
                                get: { Double(timeRoundingThreshold) },
                                set: { timeRoundingThreshold = Int($0) }
                            ), in: 0...12, step: 1)
                            Text(roundingLabel)
                                .foregroundColor(.secondary)
                                .frame(width: 160, alignment: .leading)
                        }
                        Text("0 = always exact (\"1h31m\"). 1+ = round to whole hours when ≥ that many hours away.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .onChange(of: timeRoundingThreshold) { _, _ in notifyPreferencesChanged() }
                }

                HStack(spacing: 4) {
                    Text("Preview:")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(previewMeetingText)
                        .font(.system(size: 14, weight: .medium))
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .disabled(!canEditCalendarConfig)

            Section("Recently Added") {
                Picker("Events to list:", selection: Binding(
                    get: { recentEventsLimit },
                    set: { setRecentEventsLimit($0) }
                )) {
                    Text("3").tag(3)
                    Text("5").tag(5)
                    Text("10").tag(10)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 180)

                Picker("Created within:", selection: Binding(
                    get: { recentEventsWindowDays },
                    set: { setRecentEventsWindowDays($0) }
                )) {
                    Text("24 hours").tag(1)
                    Text("3 days").tag(3)
                    Text("7 days").tag(7)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 240)

                Text("Lists events whose calendar says they were created in that window. Events added earlier never show here, however often the app restarts.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .disabled(!canEditCalendarConfig)

            Section("Notifications") {
                Toggle("Enable meeting notifications", isOn: Binding(
                    get: { meetingNotificationsEnabled },
                    set: { setMeetingNotificationsEnabled($0) }
                ))
                .disabled(!featureCalendarEnabled)

                Picker("Notify before event:", selection: $notificationMinutes) {
                    Text("1 minute").tag(1)
                    Text("3 minutes").tag(3)
                    Text("5 minutes").tag(5)
                    Text("10 minutes").tag(10)
                    Text("15 minutes").tag(15)
                }
                .disabled(!featureCalendarEnabled || !meetingNotificationsEnabled)

                Toggle("End-of-event notification", isOn: $endOfEventNotification)
                    .disabled(!featureCalendarEnabled || !meetingNotificationsEnabled)

                Toggle("Notify when a new event is added", isOn: Binding(
                    get: { notifyNewEvents },
                    set: { setConfirmationEnabled($0) { notifyNewEvents = $0 } }
                ))
                .disabled(!featureCalendarEnabled || !meetingNotificationsEnabled)

                Toggle("Notify when an invitation needs an answer", isOn: Binding(
                    get: { notifyPendingInvites },
                    set: { setConfirmationEnabled($0) { notifyPendingInvites = $0 } }
                ))
                .disabled(!featureCalendarEnabled || !meetingNotificationsEnabled)

                Toggle("Notify when an event changes time", isOn: Binding(
                    get: { notifyEventTimeChanges },
                    set: { setConfirmationEnabled($0) { notifyEventTimeChanges = $0 } }
                ))
                .disabled(!featureCalendarEnabled || !meetingNotificationsEnabled)

                Text("Unanswered invitations also show a count in the menu bar and a section in the menu, independent of these toggles.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text("Events that change time also show an orange count in the menu bar and a section in the menu, independent of these toggles.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("Keyboard Shortcuts") {
                KeyboardShortcuts.Recorder("Join meeting:", name: .joinNextMeeting)
                KeyboardShortcuts.Recorder("Open menu:", name: .openMenu)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .padding()
        .onAppear(perform: refreshAuthStatus)
        .onReceive(NotificationCenter.default.publisher(for: .EKEventStoreChanged)) { _ in
            refreshAuthStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshAuthStatus()
        }
        .onChange(of: calendarProvider) { _, _ in
            if featureCalendarEnabled && !canEnableCalendarFeature {
                featureCalendarEnabled = false
            }
            notifyPreferencesChanged()
            refreshAuthStatus()
        }
    }

    @ViewBuilder
    private func permissionStatusRow(granted: Bool, grantedText: String, missingText: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundColor(granted ? .green : .orange)
            Text(granted ? grantedText : missingText)
        }
    }

    private var calendarList: some View {
        let grouped = Dictionary(grouping: meetingManager.calendars, by: { $0.source })
        return ForEach(grouped.keys.sorted(), id: \.self) { source in
            Section(source) {
                ForEach(grouped[source] ?? [], id: \.id) { calendar in
                    Toggle(isOn: Binding(
                        get: { selectedCalendarIDs.contains(calendar.id) },
                        set: { isSelected in
                            if isSelected {
                                selectedCalendarIDs.insert(calendar.id)
                            } else {
                                selectedCalendarIDs.remove(calendar.id)
                            }
                            saveSelectedCalendars()
                            Task { await meetingManager.refreshEvents() }
                        }
                    )) {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(Color(hex: calendar.color) ?? .accentColor)
                                .frame(width: 12, height: 12)
                            Text(calendar.title)
                        }
                    }
                }
            }
        }
    }

    private func refreshAuthStatus() {
        calendarAuthStatus = calendarAuthorization()
        if hasMacCalendarPermission {
            if meetingManager.calendars.isEmpty {
                Task { await meetingManager.loadCalendars() }
            }
            loadSelectedCalendars()
        }

        notificationAuthorization { granted in
            notificationsAuthorized = granted
            if !granted {
                meetingNotificationsEnabled = false
            }
        }
    }

    private func setCalendarFeatureEnabled(_ enabled: Bool) {
        guard enabled else {
            featureCalendarEnabled = false
            notifyPreferencesChanged()
            return
        }

        if canEnableCalendarFeature {
            featureCalendarEnabled = true
            notifyPreferencesChanged()
            return
        }

        if calendarProvider == CalendarProvider.eventKit.rawValue {
            grantCalendarAccess()
        } else {
            Task { await signInWithGoogle() }
        }
    }

    private func setMeetingNotificationsEnabled(_ enabled: Bool) {
        guard enabled else {
            meetingNotificationsEnabled = false
            notifyPreferencesChanged()
            return
        }
        guard notificationsAuthorized else {
            requestNotificationAccess()
            return
        }
        meetingNotificationsEnabled = true
        notifyPreferencesChanged()
    }

    /// The confirmation toggles piggyback on the notification permission:
    /// enabling either one first ensures the system authorization exists.
    private func setConfirmationEnabled(
        _ enabled: Bool,
        assign: @escaping (Bool) -> Void
    ) {
        guard enabled else {
            assign(false)
            notifyPreferencesChanged()
            return
        }
        guard notificationsAuthorized else {
            pendingConfirmationAssign = assign
            requestNotificationAccess()
            return
        }
        assign(true)
        notifyPreferencesChanged()
    }

    private func openCalendarPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
            openSettingsURL(url)
        }
    }

    private func openNotificationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.notifications") {
            openSettingsURL(url)
        }
    }

    private func grantCalendarAccess() {
        DispatchQueue.main.async {
            Task { await requestCalendarAccess() }
        }
    }

    private func requestCalendarAccess() async {
        isRequestingAccess = true
        defer { isRequestingAccess = false }
        do {
            let granted = try await meetingManager.requestAccess()
            calendarAuthStatus = EKEventStore.authorizationStatus(for: .event)
            if granted {
                AppLogger.info("Calendar access granted", category: "Permissions")
                await meetingManager.loadCalendars()
                loadSelectedCalendars()
                featureCalendarEnabled = true
                notifyPreferencesChanged()
            } else {
                AppLogger.warning("Calendar access denied by user", category: "Permissions")
            }
        } catch {
            AppLogger.error("Calendar access request failed: \(error.localizedDescription)", category: "Permissions")
            calendarAuthStatus = EKEventStore.authorizationStatus(for: .event)
            featureCalendarEnabled = false
        }
    }

    /// Finishes the confirmation-toggle enable that triggered the
    /// authorization request: without this the flag stays off even when
    /// the system answers granted, and the toggle reads back off.
    private func completePendingConfirmation(_ enabled: Bool) {
        pendingConfirmationAssign?(enabled)
        pendingConfirmationAssign = nil
    }

    private func requestNotificationAccess() {
        guard isRuntimeBundlePresent else {
            AppLogger.warning("Cannot request notification access — no app bundle (running outside .app bundle?)", category: "Permissions")
            return
        }
        notificationCenterAuthorizationStatus { [openNotificationSettings] status in
            switch status {
            case .authorized, .provisional:
                Task { @MainActor in
                    notificationsAuthorized = true
                    meetingNotificationsEnabled = true
                    completePendingConfirmation(true)
                    notifyPreferencesChanged()
                    AppLogger.info("Notification access already granted", category: "Permissions")
                }
            case .notDetermined:
                notificationCenterRequestAuthorization { [notifyPreferencesChanged] granted in
                    Task { @MainActor in
                        notificationsAuthorized = granted
                        meetingNotificationsEnabled = granted
                        completePendingConfirmation(granted)
                        notifyPreferencesChanged()
                        AppLogger.info("Notification access request result: \(granted ? "granted" : "denied")", category: "Permissions")
                    }
                }
            case .denied:
                Task { @MainActor in
                    notificationsAuthorized = false
                    meetingNotificationsEnabled = false
                    completePendingConfirmation(false)
                    AppLogger.warning("Notification access denied — opening System Settings", category: "Permissions")
                    openNotificationSettings()
                }
            @unknown default:
                Task { @MainActor in
                    notificationsAuthorized = false
                    meetingNotificationsEnabled = false
                    completePendingConfirmation(false)
                    AppLogger.warning("Unknown notification authorization status: \(status.rawValue)", category: "Permissions")
                }
            }
        }
    }

    private func signInWithGoogle() async {
        do {
            try await googleAuth.signIn()
            if googleAuth.isAuthenticated {
                AppLogger.info("Google sign-in successful", category: "Permissions")
                featureCalendarEnabled = true
                notifyPreferencesChanged()
            }
        } catch {
            AppLogger.error("Google sign-in failed: \(error.localizedDescription)", category: "Permissions")
            featureCalendarEnabled = false
        }
    }

    private func loadSelectedCalendars() {
        guard let data = defaults.data(forKey: Constants.Defaults.selectedCalendars),
              let ids = try? JSONDecoder().decode([String].self, from: data) else {
            selectedCalendarIDs = Set(meetingManager.calendars.map { $0.id })
            return
        }
        selectedCalendarIDs = Set(ids)
    }

    private func saveSelectedCalendars() {
        let ids = Array(selectedCalendarIDs)
        if let data = try? JSONEncoder().encode(ids) {
            defaults.set(data, forKey: Constants.Defaults.selectedCalendars)
        }
    }

    private func setRecentEventsLimit(_ value: Int) {
        defaults.set(value, forKey: Constants.Defaults.recentEventsLimit)
        notifyPreferencesChanged()
    }

    private func setRecentEventsWindowDays(_ value: Int) {
        defaults.set(value, forKey: Constants.Defaults.recentEventsWindowDays)
        notifyPreferencesChanged()
    }

    private func setFetchHorizonDays(_ value: Int) {
        defaults.set(value, forKey: Constants.Defaults.fetchHorizonDays)
        notifyPreferencesChanged()
    }

    private func notifyPreferencesChanged() {
        NotificationCenter.default.post(name: .businessBarPreferencesDidChange, object: nil)
    }

    /// Rounding label shown beside the threshold slider.
    private var roundingLabel: String {
        if timeRoundingThreshold == 0 {
            return "Always exact"
        } else {
            return "Round when ≥\(timeRoundingThreshold)h away"
        }
    }

    /// One-line status bar sample that follows the title and time settings.
    private var previewMeetingText: String {
        let sample = "Quarterly Platform Architecture Review Meeting"
        let truncated = sample.truncated(to: titleMaxLength)
        switch timeFormat {
        case "relative":
            if timeRoundingThreshold > 0 && timeRoundingThreshold <= 1 {
                return "\(truncated) in 2h  "
            } else {
                return "\(truncated) in 1h31m  "
            }
        case "absolute":
            return "\(truncated) (10:00-10:30)  "
        default:
            return "\(truncated) in 1h31m  "
        }
    }
}

// MARK: - CalendarProvider

enum CalendarProvider: String, CaseIterable {
    case eventKit = "EventKit"
    case google   = "Google"
}

// MARK: - Color+Hex (shared helper)

extension Color {
    init?(hex: String) {
        let h = hex.trimmingCharacters(in: .whitespacesAndNewlines)
                   .replacingOccurrences(of: "#", with: "")
        guard h.count == 6, let rgb = UInt64(h, radix: 16) else { return nil }
        self.init(
            red:   Double((rgb & 0xFF0000) >> 16) / 255,
            green: Double((rgb & 0x00FF00) >>  8) / 255,
            blue:  Double( rgb & 0x0000FF       ) / 255
        )
    }
}
