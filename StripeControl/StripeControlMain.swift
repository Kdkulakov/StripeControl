import AppKit
import Combine
import OSLog
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let store: ButtonStore
    private let touchBar = TouchBarController()
    private let runner = ActionRunner()
    private let alertMonitor = MetricAlertMonitor()
    private let notificationInbox: NotificationInbox
    private let notificationReceiver: NotificationReceiver
    private let tunnelConnection: TunnelConnection
    private let logger = Logger(subsystem: "local.stripecontrol", category: "lifecycle")
    private var subscriptions = Set<AnyCancellable>()
    private var statusItem: NSStatusItem?
    private var editor: NSWindow?
    private var notificationWindow: NSWindow?
    private var tunnelWindow: NSWindow?
    private var handlingActionError = false
    private var activeBundleID: String?
    private var automaticAlerts = UserDefaults.standard.object(forKey: "automaticMetricAlerts") as? Bool ?? true
    private var deviceSleeping = false
    private var screensSleeping = false
    private var sessionActive = true

    override init() {
        let support = URL.applicationSupportDirectory.appending(path: "StripeControl", directoryHint: .isDirectory)
        store = ButtonStore(fileURL: support.appending(path: "buttons.json"))
        let inbox = NotificationInbox(fileURL: support.appending(path: "notifications.json"))
        notificationInbox = inbox
        let receiver = NotificationReceiver(supportDirectory: support, inbox: inbox)
        notificationReceiver = receiver
        tunnelConnection = TunnelConnection(receiver: receiver)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        status.button?.image = NSImage(systemSymbolName: "rectangle.split.3x1", accessibilityDescription: "StripeControl")
        status.button?.toolTip = "StripeControl"
        statusItem = status

        touchBar.performAction = { [weak self] in self?.runner.run($0) }
        touchBar.openEditor = { [weak self] in self?.showEditor() }
        runner.reportFailure = { [weak self] in self?.showActionError($0) }
        alertMonitor.present = { [weak self] alerts in self?.touchBar.showAlerts(alerts) ?? false }
        alertMonitor.setEnabled(automaticAlerts)
        notificationReceiver.present = { [weak self] notification in
            guard let self, !self.deviceSleeping, !self.screensSleeping, self.sessionActive else { return }
            self.touchBar.showNotification(notification.bannerText, link: notification.url)
        }

        activeBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        store.$layout.sink { [weak self] layout in
            guard let self else { return }
            self.touchBar.updateExternalVolume(layout.externalVolume)
            self.touchBar.updateButtons(layout.visibleButtons(for: self.activeBundleID))
            self.alertMonitor.configure(layout: layout)
        }
            .store(in: &subscriptions)
        touchBar.$isRegistered.sink { [weak self] registered in
            self?.updateMenu(registered: registered)
            self?.updateAlertAvailability(registered: registered)
        }
            .store(in: &subscriptions)

        touchBar.register()
        logger.notice("Control Strip registration requested: \(self.touchBar.isRegistered)")
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil
        )
        let alertsEvents: [(Notification.Name, Selector)] = [
            (NSWorkspace.screensDidSleepNotification, #selector(screensDidSleep)),
            (NSWorkspace.screensDidWakeNotification, #selector(screensDidWake)),
            (NSWorkspace.sessionDidResignActiveNotification, #selector(sessionDidResign)),
            (NSWorkspace.sessionDidBecomeActiveNotification, #selector(sessionDidActivate))
        ]
        for (event, method) in alertsEvents {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: method, name: event, object: nil)
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(didActivateApplication(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil
        )
        if UserDefaults.standard.bool(forKey: "receivesMCPNotifications") { notificationReceiver.start() }
        tunnelConnection.startIfEnabled()
        showEditor()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showEditor()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        alertMonitor.setAvailable(false)
        notificationReceiver.stop()
        touchBar.unregister()
        logger.notice("StripeControl stopped")
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard tunnelConnection.state.isActive else { return .terminateNow }
        Task {
            await tunnelConnection.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func updateMenu(registered: Bool) {
        statusItem?.menu = makeCommandMenu(registered: registered)

        let menuBar = NSMenu()
        let applicationItem = NSMenuItem(title: "StripeControl", action: nil, keyEquivalent: "")
        applicationItem.submenu = makeCommandMenu(registered: registered)
        menuBar.addItem(applicationItem)

        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector("undo:"), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector("redo:"), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        menuBar.addItem(editItem)
        NSApp.mainMenu = menuBar
    }

    private func makeCommandMenu(registered: Bool) -> NSMenu {
        let menu = NSMenu(title: "StripeControl")
        menu.autoenablesItems = false
        let panel = menu.addItem(
            withTitle: registered ? "Show on Touch Bar" : "Touch Bar Integration Unavailable",
            action: #selector(showPanel),
            keyEquivalent: ""
        )
        panel.target = self
        panel.isEnabled = registered

        let preview = menu.addItem(
            withTitle: "Preview Notification", action: #selector(previewNotification), keyEquivalent: ""
        )
        preview.target = self
        preview.isEnabled = registered

        let inbox = menu.addItem(withTitle: "ChatGPT Notifications…", action: #selector(showNotificationInbox), keyEquivalent: "")
        inbox.target = self
        let connection = menu.addItem(withTitle: "Connect to ChatGPT…", action: #selector(configureNotificationReceiver), keyEquivalent: "")
        connection.target = self

        let preferences = menu.addItem(withTitle: "Customize Touch Bar…", action: #selector(showEditor), keyEquivalent: ",")
        preferences.target = self
        let resetTimer = menu.addItem(withTitle: "Reset Focus Timer", action: #selector(resetFocusTimer), keyEquivalent: "")
        resetTimer.target = self
        let alerts = menu.addItem(withTitle: "Open Touch Bar for Alerts", action: #selector(toggleAlerts), keyEquivalent: "")
        alerts.target = self
        alerts.state = automaticAlerts ? .on : .off
        menu.addItem(.separator())
        let quit = menu.addItem(withTitle: "Quit StripeControl", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        return menu
    }

    @objc private func showPanel() {
        touchBar.show()
    }

    @objc private func previewNotification() {
        touchBar.showNotification(
            "StripeControl notification preview. Long messages scroll from right to left. " +
            "Tap the blue banner to open ChatGPT in your browser. " +
            "Tap × on the right or wait five seconds to dismiss the notification.",
            link: URL(string: "https://chatgpt.com/")
        )
    }

    @objc private func showEditor() {
        if editor == nil {
            let window = NSWindow(contentViewController: NSHostingController(
                rootView: EditorView(store: store, touchBar: touchBar)
            ))
            window.title = "StripeControl"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.isReleasedWhenClosed = false
            window.contentMinSize = NSSize(width: 480, height: 340)
            window.setContentSize(NSSize(width: 520, height: 370))
            window.center()
            window.delegate = self
            editor = window
        }
        if let editor { showWindow(editor) }
    }

    func windowWillClose(_ notification: Notification) {
        let closing = notification.object as? NSWindow
        if [editor, notificationWindow, tunnelWindow].compactMap({ $0 }).contains(where: { $0 !== closing && ($0.isVisible || $0.isMiniaturized) }) {
            return
        }
        NSApp.setActivationPolicy(.accessory)
    }

    @objc private func showNotificationInbox() {
        notificationInbox.reload()
        if notificationWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: NotificationInboxView(inbox: notificationInbox)))
            window.title = "ChatGPT Notifications"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.isReleasedWhenClosed = false
            window.contentMinSize = NSSize(width: 500, height: 300)
            window.setContentSize(NSSize(width: 580, height: 380))
            window.center()
            window.delegate = self
            notificationWindow = window
        }
        if let notificationWindow { showWindow(notificationWindow) }
    }

    private func showWindow(_ window: NSWindow) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        if window.isMiniaturized { window.deminiaturize(nil) }
        (window.attachedSheet ?? window).makeKeyAndOrderFront(nil)
    }

    @objc private func configureNotificationReceiver() {
        if tunnelWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(
                rootView: TunnelSettingsView(connection: tunnelConnection, receiver: notificationReceiver)
            ))
            window.title = "ChatGPT Connection"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.isReleasedWhenClosed = false
            window.contentMinSize = NSSize(width: 520, height: 410)
            window.setContentSize(NSSize(width: 560, height: 430))
            window.center()
            window.delegate = self
            tunnelWindow = window
        }
        if let tunnelWindow { showWindow(tunnelWindow) }
    }

    @objc private func didWake() {
        deviceSleeping = false
        touchBar.refreshAfterWake()
        updateAlertAvailability()
    }

    @objc private func willSleep() {
        deviceSleeping = true
        updateAlertAvailability()
        touchBar.hide()
    }

    @objc private func screensDidSleep() {
        screensSleeping = true
        updateAlertAvailability()
    }

    @objc private func screensDidWake() {
        screensSleeping = false
        touchBar.refreshLauncher()
        updateAlertAvailability()
    }

    @objc private func sessionDidResign() {
        sessionActive = false
        updateAlertAvailability()
    }

    @objc private func sessionDidActivate() {
        sessionActive = true
        touchBar.refreshLauncher()
        updateAlertAvailability()
    }

    private func updateAlertAvailability(registered: Bool? = nil) {
        let ready = (registered ?? touchBar.isRegistered) && !deviceSleeping && !screensSleeping && sessionActive
        alertMonitor.setAvailable(ready)
    }

    @objc private func toggleAlerts() {
        automaticAlerts.toggle()
        UserDefaults.standard.set(automaticAlerts, forKey: "automaticMetricAlerts")
        alertMonitor.setEnabled(automaticAlerts)
        updateMenu(registered: touchBar.isRegistered)
    }

    @objc private func didActivateApplication(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        activeBundleID = app.bundleIdentifier
        touchBar.updateButtons(store.layout.visibleButtons(for: activeBundleID))
    }

    @objc private func resetFocusTimer() {
        touchBar.resetFocusTimer()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    private func showActionError(_ error: Error) {
        guard !handlingActionError else { return }
        handlingActionError = true
        defer { handlingActionError = false }
        touchBar.hide()
        NSApp.activate()

        let alert = NSAlert()
        alert.messageText = "StripeControl Action Unavailable"
        alert.informativeText = error.localizedDescription
        let needsAccess: Bool
        if case ActionRunner.Failure.accessibility = error {
            needsAccess = true
            alert.addButton(withTitle: "Open Settings")
        } else {
            needsAccess = false
        }
        alert.addButton(withTitle: "Close")
        if alert.runModal() == .alertFirstButtonReturn, needsAccess,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

@main
struct StripeControlMain {
    @MainActor
    static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.setActivationPolicy(.accessory)
        application.delegate = delegate
        withExtendedLifetime(delegate) {
            application.run()
        }
    }
}
