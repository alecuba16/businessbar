import AppKit
import BusinessBarCore

enum MenuBuilder {
    @MainActor
    static func build(
        events: [CalendarEvent],
        nextEvent: CalendarEvent?,
        isLoading: Bool,
        noSleepManager: NoSleepManager,
        onJoinMeeting: @escaping (CalendarEvent) -> Void,
        onDismissEvent: @escaping (String) -> Void,
        onMarkRecentAsRead: @escaping (String) -> Void,
        onToggleNoSleep: @escaping () -> Void,
        onActivateNoSleep: @escaping (TimeInterval?) -> Void,
        onDeactivateNoSleep: @escaping () -> Void,
        onShowPreferences: @escaping () -> Void,
        onQuit: @escaping () -> Void,
        onToggleCompanionChat: @escaping () -> Void,
        showEvents: Bool,
        showNoSleep: Bool,
        showCompanion: Bool,
        pendingRSVPEvents: [CalendarEvent],
        onRespondInvite: @escaping (CalendarEvent, CalendarEvent.RSVPStatus) -> Void,
        onOpenInviteInCalendar: @escaping (CalendarEvent) -> Void,
        recentEvents: [CalendarEvent] = [],
        timeChangedEvents: [CalendarEvent] = [],
        onMarkAllRecentAsRead: @escaping () -> Void = {},
        onDismissAllRecentEvents: @escaping () -> Void = {},
        onMarkTimeChangedAsRead: @escaping (CalendarEvent) -> Void = { _ in },
        onMarkAllTimeChangedAsRead: @escaping () -> Void = {},
        onDismissAllTimeChanged: @escaping () -> Void = {},
        defaults: UserDefaults = .standard
    ) -> NSMenu {
        let menu = NSMenu()
        
        if showEvents {
            if isLoading {
                let loadingItem = NSMenuItem(title: "Loading events...", action: nil, keyEquivalent: "")
                loadingItem.isEnabled = false
                menu.addItem(loadingItem)
            } else {
                addEventSection(to: menu, events: events, defaults: defaults, onJoinMeeting: onJoinMeeting, onDismissEvent: onDismissEvent)
            }
        } else {
            let disabledItem = NSMenuItem(title: "Calendar integration disabled", action: nil, keyEquivalent: "")
            disabledItem.isEnabled = false
            menu.addItem(disabledItem)
        }

        if showEvents {
            addInvitesSection(to: menu, pendingRSVPEvents: pendingRSVPEvents, onRespondInvite: onRespondInvite, onOpenInviteInCalendar: onOpenInviteInCalendar)
            addRecentSection(to: menu, recentEvents: recentEvents, onJoinMeeting: onJoinMeeting, onDismissEvent: onDismissEvent, onMarkRecentAsRead: onMarkRecentAsRead, onMarkAllRecentAsRead: onMarkAllRecentAsRead, onDismissAllRecentEvents: onDismissAllRecentEvents)
            addTimeChangedSection(to: menu, timeChangedEvents: timeChangedEvents, onJoinMeeting: onJoinMeeting, onDismissEvent: onDismissEvent, onMarkTimeChangedAsRead: onMarkTimeChangedAsRead, onMarkAllTimeChangedAsRead: onMarkAllTimeChangedAsRead, onDismissAllTimeChanged: onDismissAllTimeChanged)
        }

        menu.addItem(NSMenuItem.separator())

        if showEvents, let nextEvent = nextEvent, nextEvent.meetingLink != nil {
            let joinItem = NSMenuItem(title: "Join Next Meeting", action: #selector(MenuActionHandler.joinNextMeeting), keyEquivalent: "j")
            joinItem.representedObject = MenuAction.joinNextMeeting(nextEvent, onJoinMeeting)
            joinItem.target = MenuActionHandler.shared
            menu.addItem(joinItem)
        }

        let createItem = NSMenuItem(title: "Create Meeting...", action: nil, keyEquivalent: "")
        createItem.isEnabled = false
        menu.addItem(createItem)

        menu.addItem(NSMenuItem.separator())

        if showNoSleep {
            addNoSleepSection(to: menu, noSleepManager: noSleepManager, onToggleNoSleep: onToggleNoSleep, onActivateNoSleep: onActivateNoSleep, onDeactivateNoSleep: onDeactivateNoSleep)
        } else {
            let disabledItem = NSMenuItem(title: "NoSleep disabled", action: nil, keyEquivalent: "")
            disabledItem.isEnabled = false
            menu.addItem(disabledItem)
        }
        
        if showCompanion {
            let chatItem = NSMenuItem(title: "Toggle Companion Chat", action: #selector(MenuActionHandler.toggleCompanionChat), keyEquivalent: "")
            chatItem.representedObject = MenuAction.toggleCompanionChat(onToggleCompanionChat)
            chatItem.target = MenuActionHandler.shared
            menu.addItem(chatItem)
        }

        menu.addItem(NSMenuItem.separator())
        
        let prefsItem = NSMenuItem(title: "Preferences...", action: #selector(MenuActionHandler.showPreferences), keyEquivalent: ",")
        prefsItem.representedObject = MenuAction.showPreferences(onShowPreferences)
        prefsItem.target = MenuActionHandler.shared
        menu.addItem(prefsItem)
        
        let quitItem = NSMenuItem(title: "Quit BusinessBar", action: #selector(MenuActionHandler.quit), keyEquivalent: "q")
        quitItem.representedObject = MenuAction.quit(onQuit)
        quitItem.target = MenuActionHandler.shared
        menu.addItem(quitItem)
        
        return menu
    }
    
    /// Invitations awaiting a reply. The header row is disabled so it works
    /// as a section label. Each row opens a submenu with Yes / Maybe / No,
    /// answered through the active backend, plus Open in Calendar as the
    /// fallback when the backend cannot write.
    @MainActor
    private static func addInvitesSection(to menu: NSMenu, pendingRSVPEvents: [CalendarEvent], onRespondInvite: @escaping (CalendarEvent, CalendarEvent.RSVPStatus) -> Void, onOpenInviteInCalendar: @escaping (CalendarEvent) -> Void) {
        guard !pendingRSVPEvents.isEmpty else { return }

        menu.addItem(NSMenuItem.separator())

        let header = NSMenuItem(title: "Pending invitations", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        for event in pendingRSVPEvents {
            var title = "\(event.title) \u{00b7} \(formatter.string(from: event.startDate))"
            if let organizer = event.organizer, !organizer.isEmpty {
                title += " \u{00b7} \(organizer)"
            }
            // The row only opens its submenu: a row action would never run,
            // AppKit ignores it once a submenu is attached.
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = createInviteSubmenu(for: event, onRespondInvite: onRespondInvite, onOpenInviteInCalendar: onOpenInviteInCalendar)
            menu.addItem(item)
        }
    }

    @MainActor
    private static func createInviteSubmenu(for event: CalendarEvent, onRespondInvite: @escaping (CalendarEvent, CalendarEvent.RSVPStatus) -> Void, onOpenInviteInCalendar: @escaping (CalendarEvent) -> Void) -> NSMenu {
        let submenu = NSMenu()

        let answers: [(String, CalendarEvent.RSVPStatus)] = [
            ("Yes", .accepted),
            ("Maybe", .tentative),
            ("No", .declined)
        ]
        for (title, status) in answers {
            let item = NSMenuItem(title: title, action: #selector(MenuActionHandler.respondToInvite), keyEquivalent: "")
            item.representedObject = MenuAction.respondToInvite(event, status, onRespondInvite)
            item.target = MenuActionHandler.shared
            submenu.addItem(item)
        }

        submenu.addItem(NSMenuItem.separator())

        let openItem = NSMenuItem(title: "Open in Calendar", action: #selector(MenuActionHandler.openInviteInCalendar), keyEquivalent: "")
        openItem.representedObject = MenuAction.openInviteInCalendar(event, onOpenInviteInCalendar)
        openItem.target = MenuActionHandler.shared
        submenu.addItem(openItem)

        return submenu
    }

    /// Events the app saw appear for the first time inside the configured
    /// first-seen window. Click joins when a meeting link exists; the
    /// submenu offers Join, Mark as read (row leaves the region without
    /// touching the agenda), and Dismiss (event hidden everywhere).
    /// Mark all as read clears the region without hiding anything;
    /// Dismiss all applies the per-row Dismiss to every listed row.
    @MainActor
    private static func addRecentSection(to menu: NSMenu, recentEvents: [CalendarEvent], onJoinMeeting: @escaping (CalendarEvent) -> Void, onDismissEvent: @escaping (String) -> Void, onMarkRecentAsRead: @escaping (String) -> Void, onMarkAllRecentAsRead: @escaping () -> Void, onDismissAllRecentEvents: @escaping () -> Void) {
        guard !recentEvents.isEmpty else { return }

        menu.addItem(NSMenuItem.separator())

        let header = NSMenuItem(title: "Recently added", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        for event in recentEvents {
            let item = NSMenuItem(
                title: "\(event.title) \u{00b7} \(formatter.string(from: event.startDate))",
                action: #selector(MenuActionHandler.eventClicked),
                keyEquivalent: ""
            )
            item.representedObject = MenuAction.eventClicked(event, onJoinMeeting, onDismissEvent)
            item.target = MenuActionHandler.shared
            item.submenu = createRecentEventSubmenu(for: event, onJoinMeeting: onJoinMeeting, onDismissEvent: onDismissEvent, onMarkRecentAsRead: onMarkRecentAsRead, markReadTitle: "Mark as read")
            menu.addItem(item)
        }

        menu.addItem(bulkRow("Mark all as read", action: #selector(MenuActionHandler.markAllRecentAsRead), representedObject: MenuAction.markAllRecentAsRead(onMarkAllRecentAsRead)))
        menu.addItem(bulkRow("Dismiss all", action: #selector(MenuActionHandler.dismissAllRecentEvents), representedObject: MenuAction.dismissAllRecentEvents(onDismissAllRecentEvents)))
    }

    /// Recent rows keep a submenu even without a meeting link, because
    /// Mark as read and Dismiss never depend on the link.
    @MainActor
    private static func createRecentEventSubmenu(for event: CalendarEvent, onJoinMeeting: @escaping (CalendarEvent) -> Void, onDismissEvent: @escaping (String) -> Void, onMarkRecentAsRead: @escaping (String) -> Void, markReadTitle: String = "Mark as read") -> NSMenu {
        let submenu = NSMenu()

        if event.meetingLink != nil {
            let joinItem = NSMenuItem(title: "Join Meeting", action: #selector(MenuActionHandler.joinMeeting), keyEquivalent: "")
            joinItem.representedObject = MenuAction.joinMeeting(event, onJoinMeeting)
            joinItem.target = MenuActionHandler.shared
            submenu.addItem(joinItem)
        }

        let readItem = NSMenuItem(title: markReadTitle, action: #selector(MenuActionHandler.markRecentAsRead), keyEquivalent: "")
        readItem.representedObject = MenuAction.markRecentAsRead(event.id, onMarkRecentAsRead)
        readItem.target = MenuActionHandler.shared
        submenu.addItem(readItem)

        let dismissItem = NSMenuItem(title: "Dismiss", action: #selector(MenuActionHandler.dismissEvent), keyEquivalent: "")
        dismissItem.representedObject = MenuAction.dismissEvent(event.id, onDismissEvent)
        dismissItem.target = MenuActionHandler.shared
        submenu.addItem(dismissItem)

        return submenu
    }

    /// Events whose start or end moved after the app had already seen
    /// them. Rows mirror the recently-added rows so a moved meeting stays
    /// clickable: join when a link exists, submenu offers Join, Mark as
    /// read (flag leaves, a later shift flags again), and Dismiss. Bulk
    /// rows mirror the recently-added bulk rows.
    @MainActor
    private static func addTimeChangedSection(to menu: NSMenu, timeChangedEvents: [CalendarEvent], onJoinMeeting: @escaping (CalendarEvent) -> Void, onDismissEvent: @escaping (String) -> Void, onMarkTimeChangedAsRead: @escaping (CalendarEvent) -> Void, onMarkAllTimeChangedAsRead: @escaping () -> Void, onDismissAllTimeChanged: @escaping () -> Void) {
        guard !timeChangedEvents.isEmpty else { return }

        menu.addItem(NSMenuItem.separator())

        let header = NSMenuItem(title: "Changed times", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        for event in timeChangedEvents {
            let item = NSMenuItem(
                title: "\(event.title) \u{00b7} \(formatter.string(from: event.startDate))",
                action: #selector(MenuActionHandler.eventClicked),
                keyEquivalent: ""
            )
            item.representedObject = MenuAction.eventClicked(event, onJoinMeeting, onDismissEvent)
            item.target = MenuActionHandler.shared
            item.submenu = createRecentEventSubmenu(for: event, onJoinMeeting: onJoinMeeting, onDismissEvent: onDismissEvent, onMarkRecentAsRead: { _ in onMarkTimeChangedAsRead(event) }, markReadTitle: "Acknowledge change")
            menu.addItem(item)
        }

        menu.addItem(bulkRow("Acknowledge all", action: #selector(MenuActionHandler.markAllTimeChangedAsRead), representedObject: MenuAction.markAllTimeChangedAsRead(onMarkAllTimeChangedAsRead)))
        menu.addItem(bulkRow("Dismiss all", action: #selector(MenuActionHandler.dismissAllTimeChanged), representedObject: MenuAction.dismissAllTimeChanged(onDismissAllTimeChanged)))
    }

    /// One bulk-action row at the end of a region. Same indent level as
    /// the rows above: the label already separates controls from entries,
    /// extra indent would read as a submenu of the last row.
    @MainActor
    private static func bulkRow(_ title: String, action: Selector, representedObject: Any) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.representedObject = representedObject
        item.target = MenuActionHandler.shared
        return item
    }

    @MainActor
    private static func addEventSection(to menu: NSMenu, events: [CalendarEvent], defaults: UserDefaults, onJoinMeeting: @escaping (CalendarEvent) -> Void, onDismissEvent: @escaping (String) -> Void) {
        let calendar = Calendar.current
        let now = Date()
        let startOfToday = calendar.startOfDay(for: now)
        let startOfTomorrow = calendar.date(byAdding: .day, value: 1, to: startOfToday)!

        // Bucket by which day the event is live on, not only by its start day.
        // A full-day event spanning several days, or a block running past
        // midnight, starts before today and would otherwise fall in neither
        // bucket: it showed in the menu bar and never in this list.
        let todayEvents = events.filter {
            EventDisplayPlanner.isOnAgenda($0, dayStart: startOfToday, dayEnd: startOfTomorrow)
        }
        let todayEventIDs = Set(todayEvents.map(\.id))
        let tomorrowStart = startOfTomorrow
        let tomorrowEnd = calendar.date(byAdding: .day, value: 1, to: startOfTomorrow)!
        let tomorrowEvents = events.filter {
            EventDisplayPlanner.isOnAgenda($0, dayStart: tomorrowStart, dayEnd: tomorrowEnd)
                && !todayEventIDs.contains($0.id)
        }
        
        if !todayEvents.isEmpty {
            let todayHeader = NSMenuItem(title: "— Today —", action: nil, keyEquivalent: "")
            todayHeader.isEnabled = false
            menu.addItem(todayHeader)
            
            for event in todayEvents {
                addEventItem(to: menu, event: event, onJoinMeeting: onJoinMeeting, onDismissEvent: onDismissEvent)
            }
        }
        
        let showTomorrow = defaults.bool(forKey: Constants.Defaults.showTomorrowEvents)
        if showTomorrow && !tomorrowEvents.isEmpty {
            menu.addItem(NSMenuItem.separator())
            
            let tomorrowHeader = NSMenuItem(title: "— Tomorrow —", action: nil, keyEquivalent: "")
            tomorrowHeader.isEnabled = false
            menu.addItem(tomorrowHeader)
            
            for event in tomorrowEvents {
                addEventItem(to: menu, event: event, onJoinMeeting: onJoinMeeting, onDismissEvent: onDismissEvent)
            }
        }
        
        if todayEvents.isEmpty && (tomorrowEvents.isEmpty || !showTomorrow) {
            let noEventsItem = NSMenuItem(title: "No upcoming events", action: nil, keyEquivalent: "")
            noEventsItem.isEnabled = false
            menu.addItem(noEventsItem)
        }
    }
    
    private static let eventTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    @MainActor
    private static func addEventItem(to menu: NSMenu, event: CalendarEvent, onJoinMeeting: @escaping (CalendarEvent) -> Void, onDismissEvent: @escaping (String) -> Void) {
        let startTime = eventTimeFormatter.string(from: event.startDate)
        let endTime = eventTimeFormatter.string(from: event.endDate)
        
        let prefix = event.isHappening ? "● " : "○ "
        let title = "\(prefix)\(startTime)-\(endTime)  \(event.title)"
        
        let eventItem = NSMenuItem(title: title, action: #selector(MenuActionHandler.eventClicked), keyEquivalent: "")
        eventItem.representedObject = MenuAction.eventClicked(event, onJoinMeeting, onDismissEvent)
        eventItem.target = MenuActionHandler.shared
        
        eventItem.submenu = createEventSubmenu(for: event, onJoinMeeting: onJoinMeeting, onDismissEvent: onDismissEvent)
        
        menu.addItem(eventItem)
    }
    
    @MainActor
    private static func createEventSubmenu(for event: CalendarEvent, onJoinMeeting: @escaping (CalendarEvent) -> Void, onDismissEvent: @escaping (String) -> Void) -> NSMenu {
        let submenu = NSMenu()
        
        if event.meetingLink != nil {
            let joinItem = NSMenuItem(title: "Join Meeting", action: #selector(MenuActionHandler.joinMeeting), keyEquivalent: "")
            joinItem.representedObject = MenuAction.joinMeeting(event, onJoinMeeting)
            joinItem.target = MenuActionHandler.shared
            submenu.addItem(joinItem)
        }
        
        let dismissItem = NSMenuItem(title: "Dismiss", action: #selector(MenuActionHandler.dismissEvent), keyEquivalent: "")
        dismissItem.representedObject = MenuAction.dismissEvent(event.id, onDismissEvent)
        dismissItem.target = MenuActionHandler.shared
        submenu.addItem(dismissItem)
        
        return submenu
    }
    
    @MainActor
    private static func addNoSleepSection(to menu: NSMenu, noSleepManager: NoSleepManager, onToggleNoSleep: @escaping () -> Void, onActivateNoSleep: @escaping (TimeInterval?) -> Void, onDeactivateNoSleep: @escaping () -> Void) {
        let header = NSMenuItem(title: "— NoSleep —", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        
        if noSleepManager.isActive {
            let statusText: String
            if noSleepManager.timeRemaining.isInfinite {
                statusText = "☕️ Active"
            } else {
                let hours = Int(noSleepManager.timeRemaining) / 3600
                let minutes = (Int(noSleepManager.timeRemaining) % 3600) / 60
                
                if hours > 0 {
                    statusText = "☕️ Active — \(hours)h \(minutes)m remaining"
                } else {
                    statusText = "☕️ Active — \(minutes)m remaining"
                }
            }
            
            let statusItem = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
            statusItem.isEnabled = false
            menu.addItem(statusItem)
            
            let deactivateItem = NSMenuItem(title: "Deactivate", action: #selector(MenuActionHandler.deactivateNoSleep), keyEquivalent: "")
            deactivateItem.representedObject = MenuAction.deactivateNoSleep(onDeactivateNoSleep)
            deactivateItem.target = MenuActionHandler.shared
            menu.addItem(deactivateItem)
        } else {
            let activateItem = NSMenuItem(title: "Activate", action: #selector(MenuActionHandler.toggleNoSleep), keyEquivalent: "")
            activateItem.representedObject = MenuAction.toggleNoSleep(onToggleNoSleep)
            activateItem.target = MenuActionHandler.shared
            menu.addItem(activateItem)
        }
        
        let activateForItem = NSMenuItem(title: "Activate for...", action: nil, keyEquivalent: "")
        activateForItem.submenu = createNoSleepDurationMenu(onActivateNoSleep: onActivateNoSleep)
        menu.addItem(activateForItem)
    }
    
    @MainActor
    private static func createNoSleepDurationMenu(onActivateNoSleep: @escaping (TimeInterval?) -> Void) -> NSMenu {
        let submenu = NSMenu()

        for option in noSleepDurationOptions() {
            let title = option.title + (option.duration.flatMap(approximateEndTimeSuffix) ?? "")
            let item = NSMenuItem(title: title, action: #selector(MenuActionHandler.activateNoSleepFor), keyEquivalent: "")
            item.representedObject = MenuAction.activateNoSleepFor(option.duration, onActivateNoSleep)
            item.target = MenuActionHandler.shared
            submenu.addItem(item)
        }

        return submenu
    }

    private static func noSleepDurationOptions() -> [(title: String, duration: TimeInterval?)] {
        var options: [(String, TimeInterval?)] = [
            ("Indefinitely", nil),
            ("15 minutes", 15 * 60),
            ("30 minutes", 30 * 60)
        ]

        for hour in 1...8 {
            let label = "\(hour) hour\(hour == 1 ? "" : "s")"
            options.append((label, TimeInterval(hour * 60 * 60)))
        }

        options.append(("12 hours", 12 * 60 * 60))
        options.append(("16 hours", 16 * 60 * 60))

        return options
    }

    private static func approximateEndTimeSuffix(for duration: TimeInterval) -> String? {
        guard duration > 0 else { return nil }
        let endDate = Date().addingTimeInterval(duration)
        return " (ends ~\(durationFormatter.string(from: endDate)))"
    }

    private static var durationFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()
}

enum MenuAction {
    case joinNextMeeting(CalendarEvent, (CalendarEvent) -> Void)
    case joinMeeting(CalendarEvent, (CalendarEvent) -> Void)
    case eventClicked(CalendarEvent, (CalendarEvent) -> Void, (String) -> Void)
    case dismissEvent(String, (String) -> Void)
    case markRecentAsRead(String, (String) -> Void)
    case markAllRecentAsRead(() -> Void)
    case dismissAllRecentEvents(() -> Void)
    case markAllTimeChangedAsRead(() -> Void)
    case dismissAllTimeChanged(() -> Void)
    case toggleNoSleep(() -> Void)
    case activateNoSleepFor(TimeInterval?, (TimeInterval?) -> Void)
    case deactivateNoSleep(() -> Void)
    case showPreferences(() -> Void)
    case quit(() -> Void)
    case toggleCompanionChat(() -> Void)
    case respondToInvite(CalendarEvent, CalendarEvent.RSVPStatus, (CalendarEvent, CalendarEvent.RSVPStatus) -> Void)
    case openInviteInCalendar(CalendarEvent, (CalendarEvent) -> Void)
}

@MainActor
final class MenuActionHandler: NSObject {
    static let shared = MenuActionHandler()
    
    @objc func joinNextMeeting(_ sender: NSMenuItem) {
        guard case .joinNextMeeting(let event, let handler) = sender.representedObject as? MenuAction else { return }
        handler(event)
    }
    
    @objc func joinMeeting(_ sender: NSMenuItem) {
        guard case .joinMeeting(let event, let handler) = sender.representedObject as? MenuAction else { return }
        handler(event)
    }
    
    @objc func eventClicked(_ sender: NSMenuItem) {
        guard case .eventClicked(let event, let joinHandler, _) = sender.representedObject as? MenuAction else { return }
        if event.meetingLink != nil {
            joinHandler(event)
        }
    }
    
    @objc func dismissEvent(_ sender: NSMenuItem) {
        guard case .dismissEvent(let eventID, let handler) = sender.representedObject as? MenuAction else { return }
        handler(eventID)
    }

    @objc func markRecentAsRead(_ sender: NSMenuItem) {
        guard case .markRecentAsRead(let eventID, let handler) = sender.representedObject as? MenuAction else { return }
        handler(eventID)
    }

    @objc func markAllRecentAsRead(_ sender: NSMenuItem) {
        guard case .markAllRecentAsRead(let handler) = sender.representedObject as? MenuAction else { return }
        handler()
    }

    @objc func dismissAllRecentEvents(_ sender: NSMenuItem) {
        guard case .dismissAllRecentEvents(let handler) = sender.representedObject as? MenuAction else { return }
        handler()
    }

    @objc func markAllTimeChangedAsRead(_ sender: NSMenuItem) {
        guard case .markAllTimeChangedAsRead(let handler) = sender.representedObject as? MenuAction else { return }
        handler()
    }

    @objc func dismissAllTimeChanged(_ sender: NSMenuItem) {
        guard case .dismissAllTimeChanged(let handler) = sender.representedObject as? MenuAction else { return }
        handler()
    }
    
    @objc func toggleNoSleep(_ sender: NSMenuItem) {
        guard case .toggleNoSleep(let handler) = sender.representedObject as? MenuAction else { return }
        handler()
    }
    
    @objc func activateNoSleepFor(_ sender: NSMenuItem) {
        guard case .activateNoSleepFor(let duration, let handler) = sender.representedObject as? MenuAction else { return }
        handler(duration)
    }
    
    @objc func deactivateNoSleep(_ sender: NSMenuItem) {
        guard case .deactivateNoSleep(let handler) = sender.representedObject as? MenuAction else { return }
        handler()
    }
    
    @objc func showPreferences(_ sender: NSMenuItem) {
        guard case .showPreferences(let handler) = sender.representedObject as? MenuAction else { return }
        handler()
    }
    
    @objc func toggleCompanionChat(_ sender: NSMenuItem) {
        guard case .toggleCompanionChat(let handler) = sender.representedObject as? MenuAction else { return }
        handler()
    }
    
    @objc func respondToInvite(_ sender: NSMenuItem) {
        guard case .respondToInvite(let event, let status, let handler) = sender.representedObject as? MenuAction else { return }
        handler(event, status)
    }

    @objc func openInviteInCalendar(_ sender: NSMenuItem) {
        guard case .openInviteInCalendar(let event, let handler) = sender.representedObject as? MenuAction else { return }
        handler(event)
    }
    
    @objc func quit(_ sender: NSMenuItem) {
        guard case .quit(let handler) = sender.representedObject as? MenuAction else { return }
        handler()
    }
}
