import Foundation
import UIKit
import UserNotifications

/// Hosts the proxy and keeps it alive in the background, mirroring Android's
/// foreground service + persistent notification. On iOS the same effect is
/// achieved with: background VoIP-style (continuous) mode, a keepalive timer,
/// and a local notification whose action stops the proxy.
final class ProxyService {
    static let shared = ProxyService()

    private static let defaultsPort = "port"
    private static let defaultsAllowLan = "allow_lan"
    private static let notificationID = "proxy_service"
    private static let stopAction = "STOP_PROXY"

    private var server: HTTPProxyServer?
    private var keepAliveTimer: DispatchSourceTimer?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    private init() {
        UNUserNotificationCenter.current().delegate = NotificationDelegate.shared
        registerStopAction()
    }

    // MARK: - config persistence (UserDefaults = Android SharedPreferences)

    var savedPort: Int {
        get {
            let value = UserDefaults.standard.integer(forKey: Self.defaultsPort)
            return value == 0 ? 8888 : value
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.defaultsPort) }
    }

    var savedAllowLan: Bool {
        get { UserDefaults.standard.bool(forKey: Self.defaultsAllowLan) }
        set { UserDefaults.standard.set(newValue, forKey: Self.defaultsAllowLan) }
    }

    // MARK: - lifecycle

    func start(port: Int, allowLan: Bool) {
        stop()
        savedPort = port
        savedAllowLan = allowLan
        requestNotificationPermissionIfNeeded()

        let proxy = HTTPProxyServer(port: port, allowLan: allowLan) { clients in
            ProxyState.shared.updateClients(clients)
        }
        do {
            try proxy.start()
        } catch {
            ProxyState.shared.updateError("启动失败：\(error.localizedDescription)")
            ProxyState.shared.setRunning(false)
            return
        }
        server = proxy
        ProxyState.shared.setRunning(true, port: port)
        beginBackgroundKeepAlive()
        postRunningNotification(port: port)
    }

    func stop() {
        server?.stop()
        server = nil
        endBackgroundKeepAlive()
        clearRunningNotification()
        ProxyState.shared.setRunning(false)
    }

    func toggle(port: Int, allowLan: Bool) {
        if ProxyState.shared.running { stop() } else { start(port: port, allowLan: allowLan) }
    }

    // MARK: - background keepalive

    private func beginBackgroundKeepAlive() {
        endBackgroundKeepAlive()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "ProxyServer") { [weak self] in
            self?.endBackgroundKeepAlive()
        }

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 30, repeating: 30)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if UIApplication.shared.applicationState == .background {
                UIApplication.shared.endBackgroundTask(self.backgroundTask)
                self.backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "ProxyServer") { [weak self] in
                    self?.endBackgroundKeepAlive()
                }
            }
        }
        timer.resume()
        keepAliveTimer = timer
    }

    private func endBackgroundKeepAlive() {
        keepAliveTimer?.cancel()
        keepAliveTimer = nil
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    // MARK: - notifications

    private func requestNotificationPermissionIfNeeded() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            if settings.authorizationStatus == .notDetermined {
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
            }
        }
    }

    private func registerStopAction() {
        let stop = UNNotificationAction(identifier: Self.stopAction,
                                        title: "停止代理",
                                        options: [])
        let category = UNNotificationCategory(identifier: Self.notificationID,
                                              actions: [stop],
                                              intentIdentifiers: [],
                                              options: [])
        UNUserNotificationCenter.current().setNotificationCategories([category])
    }

    private func postRunningNotification(port: Int) {
        let content = UNMutableNotificationContent()
        content.title = "代理服务器运行中"
        content.body = "\(NetUtils.localIPv4Address()):\(port)"
        content.categoryIdentifier = Self.notificationID
        content.sound = nil

        // No repeating trigger: UNNotificationRequest is just the persistent
        // notification handle; the app keeps it visible via the category.
        let request = UNNotificationRequest(identifier: Self.notificationID,
                                            content: content,
                                            trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }

    private func clearRunningNotification() {
        UNUserNotificationCenter.current().removeDeliveredNotifications(
            withIdentifiers: [Self.notificationID]
        )
    }
}

private final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationDelegate()

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.actionIdentifier == ProxyService.stopAction {
            DispatchQueue.main.async { ProxyService.shared.stop() }
        }
        completionHandler()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([])
    }
}
