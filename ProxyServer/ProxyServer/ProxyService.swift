import Foundation
import UIKit
import UserNotifications
import AVFoundation

/// Hosts the proxy and keeps it alive in the background, mirroring Android's
/// foreground service + persistent notification. On iOS the same effect is
/// achieved with: background VoIP-style (continuous) mode, a keepalive timer,
/// and a local notification whose action stops the proxy.
final class ProxyService {
    static let shared = ProxyService()

    private static let defaultsPort = "port"
    private static let defaultsAllowLan = "allow_lan"
    private static let notificationID = "proxy_service"
    static let stopAction = "STOP_PROXY"

    private var server: HTTPProxyServer?
    private var keepAliveTimer: DispatchSourceTimer?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// Silent audio player. iOS keeps an app with an active `.playback` audio
    /// session alive indefinitely; this is what actually lets the proxy keep
    /// listening after the app is backgrounded or the screen locks.
    private var silentPlayer: AVAudioPlayer?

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

        // 1. Audio session + silent loop = the app is not suspended while the
        //    proxy is running (requires the `audio` background mode).
        activateSilentAudio()

        // 2. Also hold a background task so the first ~30s after backgrounding
        //    are covered even if audio fails to start (e.g. another app owns
        //    the audio route).
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "ProxyServer") { [weak self] in
            self?.expireBackgroundTask()
        }

        // 3. Renew the background task periodically as a secondary safety net.
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 20, repeating: 20)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            guard UIApplication.shared.applicationState == .background else { return }
            self.expireBackgroundTask()
            self.backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "ProxyServer") { [weak self] in
                self?.expireBackgroundTask()
            }
            // Re-assert the audio session after an interruption or route change.
            if self.silentPlayer?.isPlaying != true { self.activateSilentAudio() }
        }
        timer.resume()
        keepAliveTimer = timer
    }

    private func expireBackgroundTask() {
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    private func endBackgroundKeepAlive() {
        keepAliveTimer?.cancel()
        keepAliveTimer = nil
        expireBackgroundTask()
        deactivateSilentAudio()
    }

    // MARK: - silent audio keepalive

    private func activateSilentAudio() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)

            if silentPlayer == nil {
                // 0.5s of digital silence, looped forever. Amplitude is zero,
                // so nothing is audible; it only keeps the process alive.
                let player = try AVAudioPlayer(data: Self.silentWAV())
                player.numberOfLoops = -1
                player.volume = 0
                player.prepareToPlay()
                silentPlayer = player
            }
            silentPlayer?.play()
        } catch {
            // Audio is best-effort: the background task still covers ~30s.
            silentPlayer = nil
        }
    }

    private func deactivateSilentAudio() {
        silentPlayer?.stop()
        silentPlayer = nil
        try? AVAudioSession.sharedInstance().setActive(false,
                                                       options: [.notifyOthersOnDeactivation])
    }

    /// Minimal 8 kHz / 8-bit mono PCM WAV containing only silence.
    private static func silentWAV(seconds: Double = 0.5) -> Data {
        let sampleRate = 8000
        let sampleCount = Int(Double(sampleRate) * seconds)
        let dataSize = sampleCount
        var wav = Data()
        func le32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) } }
        func le16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) } }

        wav.append(contentsOf: Array("RIFF".utf8))
        le32(UInt32(36 + dataSize))
        wav.append(contentsOf: Array("WAVE".utf8))
        wav.append(contentsOf: Array("fmt ".utf8))
        le32(16)                 // PCM header size
        le16(1)                  // PCM format
        le16(1)                  // mono
        le32(UInt32(sampleRate))
        le32(UInt32(sampleRate)) // byte rate (8-bit mono)
        le16(1)                  // block align
        le16(8)                  // bits per sample
        wav.append(contentsOf: Array("data".utf8))
        le32(UInt32(dataSize))
        wav.append(Data(repeating: 0x80, count: dataSize)) // 8-bit PCM silence
        return wav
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
