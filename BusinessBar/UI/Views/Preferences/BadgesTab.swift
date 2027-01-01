import SwiftUI
import ApplicationServices
import BusinessBarCore
import Foundation
import os.log

struct BadgesTab: View {
    /// Injected from PreferencesWindow so the tab drives the shared BadgeManager
    /// rather than reading UserDefaults directly.
    @ObservedObject var badgeManager: BadgeManager
    /// Test seam: unused since the Accessibility reset moved to GeneralTab;
    /// kept as an injectable no-op so coverage fixtures keep constructing
    /// the tab without touching real TCC state.
    private let resetTCCPermission: () throws -> Int32

    @State private var showingAppPicker = false

    @AppStorage(Constants.Defaults.featureBadges)             private var featureBadgesEnabled = true
    @AppStorage(Constants.Defaults.hideIconWhenNotRunning)     private var hideWhenNotRunning     = false
    @AppStorage(Constants.Defaults.hideIconWhenNoNotification) private var hideWhenNoNotification = false
    @AppStorage(Constants.Defaults.badgePollInterval)          private var badgePollInterval      = Constants.DefaultValues.badgePollInterval
    @AppStorage(Constants.Defaults.badgeIconSize)              private var badgeIconSize          = "small"
    @AppStorage(Constants.Defaults.badgeIndicatorSize)         private var badgeIndicatorSize     = "medium"
    @AppStorage(Constants.Defaults.grayscaleWhenNoNotifications) private var grayscaleWhenNoNotifications = true

    init(
        badgeManager: BadgeManager,
        resetTCCPermission: @escaping () throws -> Int32 = {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            task.arguments = ["reset", "Accessibility", Constants.bundleIdentifier]
            try task.run()
            task.waitUntilExit()
            return task.terminationStatus
        }
    ) {
        self.badgeManager = badgeManager
        self.resetTCCPermission = resetTCCPermission
    }

    var body: some View {
        Form {
            // MARK: Monitored Apps
            Section("Badges Feature") {
                Toggle("Enable badge monitoring", isOn: $featureBadgesEnabled)
                    .onChange(of: featureBadgesEnabled) { _, enabled in
                        if enabled && !badgeManager.isAccessibilityGranted {
                            // Leave the toggle on: BadgeManager polls trust and
                            // auto-starts on grant; flipping off would strand it.
                            AppLogger.warning("Badge feature enabled without accessibility permission — prompting user", category: "Permissions")
                            badgeManager.requestAccessibilityPermission()
                            badgeManager.openAccessibilitySettings()
                        } else {
                            AppLogger.info("Badge monitoring \(enabled ? "enabled" : "disabled")", category: "Badges")
                        }
                        notifyPreferencesChanged()
                    }

                Text("When disabled, badge polling, triggers, and menu-bar icons are fully off.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("Monitored Apps") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Apps to monitor:")
                        Spacer()
                        Button("Add App") {
                            if !badgeManager.isAccessibilityGranted {
                                badgeManager.requestAccessibilityPermission()
                                badgeManager.openAccessibilitySettings()
                            } else {
                                showingAppPicker = true
                            }
                        }
                        .disabled(!featureBadgesEnabled)
                    }

                    if badgeManager.monitoredApps.isEmpty {
                        Text("No apps added yet")
                            .foregroundColor(.secondary)
                            .padding()
                    } else {
                        List {
                            ForEach(badgeManager.monitoredApps) { app in
                                HStack {
                                    if let icon = app.icon {
                                        Image(nsImage: icon)
                                            .resizable()
                                            .frame(width: 24, height: 24)
                                    }

                                    Text(app.displayName)

                                    Spacer()

                                    if let badge = app.badge {
                                        switch badge {
                                        case .known(let count):
                                            Text(count > 99 ? "99+" : "\(count)")
                                                .font(.caption)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.red)
                                                .foregroundColor(.white)
                                                .clipShape(Capsule())
                                                .accessibilityLabel("\(count) unread notifications")
                                        case .unknown:
                                            Circle()
                                                .fill(Color.red)
                                                .frame(width: 8, height: 8)
                                                .overlay(Circle().stroke(Color.white, lineWidth: 1))
                                                .accessibilityLabel("Unread notifications")
                                        }
                                    }

                                    Button {
                                        badgeManager.removeApp(app.bundleIdentifier)
                                    } label: {
                                        Image(systemName: "trash")
                                            .foregroundColor(.red)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .frame(height: 200)
                    }
                }
            }
            .disabled(!featureBadgesEnabled)

            // MARK: Settings
            Section("Settings") {
                 Toggle("Hide icon when app is not running", isOn: $hideWhenNotRunning)
                     .onChange(of: hideWhenNotRunning) { _, _ in notifyPreferencesChanged() }
                 Toggle("Hide icon when no notifications",   isOn: $hideWhenNoNotification)
                     .onChange(of: hideWhenNoNotification) { _, _ in notifyPreferencesChanged() }

                 Picker("Badge icon size:", selection: $badgeIconSize) {
                    Text("Small (14px)").tag("small")
                    Text("Medium (18px)").tag("medium")
                }
                .pickerStyle(.radioGroup)
                .onChange(of: badgeIconSize) { _, _ in notifyPreferencesChanged() }

                 Picker("Badge indicator size:", selection: $badgeIndicatorSize) {
                    Text("Small").tag("small")
                    Text("Medium").tag("medium")
                    Text("Large").tag("large")
                }
                .pickerStyle(.radioGroup)
                .onChange(of: badgeIndicatorSize) { _, _ in notifyPreferencesChanged() }

                Text("The indicator size controls the red circle and its number, not the app icon.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Toggle("Grayscale when no notifications", isOn: $grayscaleWhenNoNotifications)
                    .onChange(of: grayscaleWhenNoNotifications) { _, _ in notifyPreferencesChanged() }

                Text("When enabled, badge icons appear desaturated until a notification is present.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                VStack(alignment: .leading, spacing: 4) {
                    Picker("Badge check frequency:", selection: $badgePollInterval) {
                        Text("1 second").tag(1)
                        Text("3 seconds").tag(3)
                        Text("5 seconds").tag(5)
                        Text("10 seconds").tag(10)
                    }
                    .onChange(of: badgePollInterval) { _, _ in notifyPreferencesChanged() }

                    HStack(spacing: 4) {
                        Text("Energy impact:")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text(energyImpactLabel)
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundColor(energyImpactColor)
                    }
                }

                VStack(alignment: .leading, spacing: 12) {
                    Text("Preview")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    HStack(spacing: 16) {
                        badgePreview(count: 0, label: "No badge")
                        badgePreview(count: 3, label: "3 notifications")
                        badgePreview(count: 0, label: "No badge (grayscale)", forceGrayscale: true)
                    }
                }
                .padding(.top, 4)
            }
            .disabled(!featureBadgesEnabled)

            // MARK: Accessibility Permission
            Section("Accessibility Permission") {
                if badgeManager.isAccessibilityGranted {
                    HStack {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                        Text("Accessibility permission granted")
                    }
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.orange)
                            Text("Accessibility permission required")
                                .font(.headline)
                        }

                        Text("BusinessBar needs Accessibility access to read dock notification badge counts.")
                            .font(.caption)
                            .foregroundColor(.secondary)

                        HStack(spacing: 10) {
                            Button("Open System Settings") {
                                badgeManager.openAccessibilitySettings()
                            }
                            .buttonStyle(.borderedProminent)

                            Button("Request Permission") {
                                badgeManager.requestAccessibilityPermission()
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(.top, 2)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .padding()
        .sheet(isPresented: $showingAppPicker) {
            AppPickerView { app in
                badgeManager.addApp(app)
                showingAppPicker = false
            }
        }
        // Re-check permission whenever the preferences window comes to front
        // (e.g. user granted access in System Settings and switched back).
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // BadgeManager's own 2-second timer handles this; no extra work needed.
            // This hook is here for future use (e.g. force-refresh UI immediately).
            _ = badgeManager.isAccessibilityGranted
        }
    }

    // MARK: - Preview

    /// Sample badge icon matching the chosen icon size, indicator size, and
    /// grayscale rule.
    @ViewBuilder
    private func badgePreview(count: Int, label: String, forceGrayscale: Bool = false) -> some View {
        VStack(spacing: 6) {
            let size: CGFloat = badgeIconSize == "medium" ? 18 : 14
            let indicatorScale: CGFloat = badgeIndicatorSize == "small" ? 0.8 : (badgeIndicatorSize == "large" ? 1.4 : 1)

            ZStack {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .frame(width: size + 8, height: size + 8)

                if forceGrayscale || (count == 0 && grayscaleWhenNoNotifications) {
                    Image(systemName: "app.fill")
                        .resizable()
                        .frame(width: size, height: size)
                        .foregroundColor(.secondary)
                } else if count > 0 {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "app.fill")
                            .resizable()
                            .frame(width: size, height: size)
                            .foregroundColor(.accentColor)

                        Text("\(count)")
                            .font(.system(size: size * 0.5 * indicatorScale, weight: .bold, design: .rounded))
                            .foregroundColor(.white)
                            .padding(2 * indicatorScale)
                            .background(Color.red)
                            .clipShape(Capsule())
                            .offset(x: size * 0.2, y: -size * 0.2)
                    }
                } else {
                    Image(systemName: "app.fill")
                        .resizable()
                        .frame(width: size, height: size)
                        .foregroundColor(.secondary)
                }
            }

            Text(label)
                .font(.caption2)
                .foregroundColor(.secondary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(width: 80)
        }
    }

    private var energyImpactLabel: String {
        switch badgePollInterval {
        case 1:  return "High"
        case 3:  return "Low"
        case 5:  return "Very Low"
        case 10: return "Minimal"
        default: return "Low"
        }
    }

    private var energyImpactColor: Color {
        switch badgePollInterval {
        case 1:  return .orange
        case 3:  return .green
        case 5:  return .green
        case 10: return .green
        default: return .green
        }
    }

    private func notifyPreferencesChanged() {
        NotificationCenter.default.post(name: .businessBarPreferencesDidChange, object: nil)
    }
}
