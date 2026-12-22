import AppKit
import RecallCore
@preconcurrency import UserNotifications

final class NotificationManager: NSObject, Notifier, UNUserNotificationCenterDelegate,
    @unchecked Sendable
{
    private enum ID {
        static let done = "done", later = "later", snooze = "snooze.", run = "run", skip = "skip",
            open = "open"
    }

    private let store: Store
    /// Nil when started outside its bundle, for example with `swift run`, where the notification system would crash.
    private let center: UNUserNotificationCenter?

    /// This runner sits at Recall.app/Contents/Library/RecallRunner.app.
    private let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    init(store: Store) {
        self.store = store
        // macOS does not register apps nested inside other apps by itself, and refuses notifications from any app it has not registered.
        if Bundle.main.bundleIdentifier != nil {
            LSRegisterURL(Bundle.main.bundleURL as CFURL, true)
        }
        center = Bundle.main.bundleIdentifier == nil ? nil : .current()
    }

    func activate() {
        guard let center else { return }
        let open = UNNotificationAction(identifier: ID.open, title: "Open Task")
        let reminder =
            [
                UNNotificationAction(identifier: ID.done, title: "Done"),
                UNNotificationAction(identifier: ID.later, title: "Remind Me Later"),
            ]
            + Snooze.allCases.map {
                UNNotificationAction(
                    identifier: ID.snooze + $0.rawValue, title: "Snooze: \($0.label)")
            } + [open]
        let categories: [(RecallNotification.Kind, [UNNotificationAction])] = [
            (.reminder, reminder),
            (
                .confirm,
                [
                    UNNotificationAction(
                        identifier: ID.run, title: "Run Now", options: .authenticationRequired),
                    UNNotificationAction(identifier: ID.skip, title: "Skip"), open,
                ]
            ),
            // No Approve button here: approval needs the full command on screen, which a notification cannot show.
            (.approval, [UNNotificationAction(identifier: ID.open, title: "Review")]),
            (.result, [open]),
            (.missed, [open]),
        ]
        center.setNotificationCategories(
            Set(
                categories.map {
                    UNNotificationCategory(
                        identifier: $0.0.rawValue, actions: $0.1, intentIdentifiers: [])
                }))
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            if !granted {
                log.error(
                    "Notifications are off for Recall. \(error?.localizedDescription ?? "", privacy: .public)"
                )
            }
        }
    }

    /// The user can change this in System Settings at any time, so it is checked on every tick.
    func checkPermission() async {
        guard let settings = await center?.notificationSettings(),
            settings.authorizationStatus != .notDetermined
        else { return }
        try? store.recordNotificationsAllowed(
            settings.authorizationStatus == .authorized && settings.alertStyle != .none)
    }

    /// A question nobody can see is never answered, so there has to be a menu bar icon while one is waiting.
    @MainActor
    private func showMenuBarIcon() async -> Bool {
        guard
            NSRunningApplication.runningApplications(withBundleIdentifier: "local.recall.app")
                .isEmpty
        else { return true }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.arguments = ["--menu-bar-only"]
        do {
            _ = try await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
            return true
        } catch {
            log.error(
                "Could not open the menu bar app: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    func post(_ notification: RecallNotification) async {
        let allowed = (try? store.status().notificationsAllowed) ?? false
        if notification.kind == .approval || notification.kind == .confirm || !allowed {
            let isOpen = await showMenuBarIcon()
            // The app shows its own approval popup, with the whole command on it. The banner is only for when the app cannot be opened.
            if notification.kind == .approval, isOpen { return }
        }
        let content = UNMutableNotificationContent()
        content.title = notification.title
        content.body = notification.body
        content.sound = .default
        content.categoryIdentifier = notification.kind.rawValue
        content.threadIdentifier = notification.taskID
        content.userInfo = [
            "taskID": notification.taskID, "executionID": notification.executionID ?? "",
        ]
        do {
            try await center?.add(
                UNNotificationRequest(identifier: notification.id, content: content, trigger: nil))
        } catch {
            log.error(
                "Could not post a notification: \(error.localizedDescription, privacy: .public)")
        }
    }

    func withdraw(except identifiers: Set<String>) async {
        guard let center else { return }
        let questions = [RecallNotification.Kind.reminder, .confirm, .approval].map {
            $0.rawValue + "."
        }
        let stale = await center.deliveredNotifications().map(\.request.identifier).filter { id in
            !identifiers.contains(id) && questions.contains { id.hasPrefix($0) }
        }
        if !stale.isEmpty { center.removeDeliveredNotifications(withIdentifiers: stale) }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions { [.banner, .list, .sound] }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let info = response.notification.request.content.userInfo
        guard let taskID = info["taskID"] as? String else { return }
        let executionID = info["executionID"] as? String ?? ""
        do {
            // A notification can be answered long after the task was dealt with in the app. Done and Snooze then have nothing left to act on.
            let answered = try store.task(taskID).awaitingSince == nil
            switch response.actionIdentifier {
            case ID.done, ID.later: if answered { return }
            case let id where id.hasPrefix(ID.snooze): if answered { return }
            default: break
            }
            switch response.actionIdentifier {
            case ID.done: try store.complete(taskID)
            case ID.later:
                try store.snooze(
                    taskID,
                    until: Date().addingTimeInterval(
                        Double(store.settings().defaultSnoozeMinutes) * 60), by: .user)
            case ID.run: try store.confirm(executionID)
            case ID.skip: try store.skip(executionID)
            case let id where id.hasPrefix(ID.snooze):
                if let choice = Snooze(rawValue: String(id.dropFirst(ID.snooze.count))) {
                    try store.snooze(taskID, until: choice.date(), by: .user)
                }
            default: await openTask(taskID)
            }
        } catch {
            log.error("Notification action failed: \(error.localizedDescription, privacy: .public)")
            await openTask(taskID)
        }
    }

    @MainActor
    private func openTask(_ id: String) async {
        guard let url = URL(string: "recall://task/\(id)") else { return }
        // Naming the app stops another program from claiming the URL scheme.
        _ = try? await NSWorkspace.shared.open(
            [url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }
}
