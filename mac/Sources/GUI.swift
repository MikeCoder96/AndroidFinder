//
//  GUI.swift — the AppKit menu-bar application.
//
//  Started by Main.main() when the host is launched with no arguments (double-click / `open`) or
//  with --gui. It is an .accessory application: no Dock icon, only an NSStatusItem, plus a Settings
//  window that drives an in-process StreamHost.
//
//  This file only *drives* the engine via its onState/onStats/onProblem hooks and the log sink, and
//  runs it on a background queue.
//

import AppKit
import Foundation
import ServiceManagement

/// Strong reference to the delegate; `NSApplication.delegate` is weak.
private var gAppDelegate: AppDelegate?

/// DispatchTime at which GUI startup began, for unambiguous millisecond stage timing (the shared
/// `elapsedStamp()` is milliseconds too, but its first read is deliberately clamped to 0 by a lazy
/// global, so startup stages get their own reference point).
private var gGUILaunchNS: UInt64 = 0

private func startupMs() -> String {
    guard gGUILaunchNS != 0 else { return "?" }
    let now = DispatchTime.now().uptimeNanoseconds
    return String(format: "%.1f", Double(now >= gGUILaunchNS ? now - gGUILaunchNS : 0) / 1_000_000.0)
}

/// Entry point for GUI mode (called on the main thread from Main.main).
@MainActor
func runGUIApplication(showWindow: Bool) {
    gGUILaunchNS = DispatchTime.now().uptimeNanoseconds

    // Route log() output into the log views instead of stdout. Installed before anything logs.
    // Each line also goes to this launch's file in ~/Library/Logs/AndroidFinder (written unbuffered, so
    // a crash keeps everything up to it) and to stdout (visible when launched from a terminal). Writes
    // use the throwing API: a full disk or a closed terminal must not take the app down.
    let logFile = LogFile.open()
    logSink = { line in
        LogCenter.shared.append(line)
        let data = Data((line + "\n").utf8)
        try? FileHandle.standardOutput.write(contentsOf: data)
        try? logFile?.write(contentsOf: data)
    }

    let info = Bundle.main.infoDictionary ?? [:]
    var machine = [CChar](repeating: 0, count: 64)
    var machineSize = machine.count
    sysctlbyname("hw.model", &machine, &machineSize, nil, 0)
    log("[startup] AndroidFinder \(info["CFBundleShortVersionString"] ?? "?") (\(info["CFBundleVersion"] ?? "?")) "
        + "on \(ProcessInfo.processInfo.operatingSystemVersionString), \(String(cString: machine))")

    log("[startup] begin t=\(startupMs())ms")

    // One instance only: two copies would both create virtual displays and fight over the tablet.
    // A second copy appears in practice when System Settings' "Quit & Reopen" (after granting
    // Screen Recording) relaunches the app while it is already being started again, or on a double launch.
    // The previous copy may still be quitting (Quit & Reopen), so give it a moment before deciding.
    if let id = Bundle.main.bundleIdentifier {
        let me = ProcessInfo.processInfo.processIdentifier
        let deadline = Date().addingTimeInterval(3)
        while let other = NSRunningApplication.runningApplications(withBundleIdentifier: id)
                .first(where: { $0.processIdentifier != me && !$0.isTerminated }) {
            if Date() >= deadline {
                log("[startup] AndroidFinder is already running (pid \(other.processIdentifier)); this copy exits")
                exit(0)
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    log("[startup] NSApplication ready (policy=accessory, no Dock icon) t=\(startupMs())ms")
    let delegate = AppDelegate(forceShowWindow: showWindow)
    gAppDelegate = delegate
    app.delegate = delegate
    // SIGTERM (logout, `kill`): quit through applicationShouldTerminate
    // so displays, adb forwards and the adb device watcher are released instead of being orphaned.
    // terminate: must not run inside a main-queue block: its terminateLater wait spins a nested loop
    // that cannot drain the main queue, where the engine's "ended" reply arrives (deadlock). A
    // perform-after-delay runs it from the run loop instead.
    signalStopHook = {
        DispatchQueue.main.async { NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0) }
    }
    installSignalCleanup()
    app.run()
}

// MARK: - preferences

/// Everything the Settings window edits, persisted so a relaunch or login keeps the user's choices.
struct HostPrefs {
    /// Run as a service that connects whenever a tablet app is open.
    var autoConnect = true
    var useUSB = true
    var useWiFi = true
    /// Tablets at fixed network addresses ("host" or "host:port"), comma or space separated.
    var addresses = ""
    var batterySaver = true

    private static let key = "HostPrefs.v4"

    static func load() -> HostPrefs {
        var p = HostPrefs()
        guard let d = UserDefaults.standard.dictionary(forKey: key) else { return p }
        if let v = d["autoConnect"] as? Bool { p.autoConnect = v }
        if let v = d["useUSB"] as? Bool { p.useUSB = v }
        if let v = d["useWiFi"] as? Bool { p.useWiFi = v }
        if let v = d["addresses"] as? String { p.addresses = v }
        if let v = d["batterySaver"] as? Bool { p.batterySaver = v }
        return p
    }

    func save() {
        UserDefaults.standard.set([
            "autoConnect": autoConnect, "useUSB": useUSB, "useWiFi": useWiFi,
            "addresses": addresses, "batterySaver": batterySaver,
        ] as [String: Any], forKey: HostPrefs.key)
    }

    var addressList: [String] {
        addresses.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\n" }).map(String.init)
    }

    /// Engine options: a service that waits for tablet apps and reconnects by itself.
    func engineOptions() -> HostOptions {
        var o = HostOptions()
        o.useUSB = useUSB
        o.useWiFi = useWiFi
        o.addresses = addressList
        o.batterySaver = batterySaver
        o.service = true
        return o
    }
}

/// Tablets the user allowed (DeviceManager approval keys: Wi-Fi tablets, and USB devices switched into
/// accessory mode). UserDefaults is safe to read from the manager's threads.
enum TabletApprovals {
    private static let key = "ApprovedTablets"
    static func contains(_ k: String) -> Bool { (UserDefaults.standard.stringArray(forKey: key) ?? []).contains(k) }
    static func add(_ k: String) {
        var all = UserDefaults.standard.stringArray(forKey: key) ?? []
        if !all.contains(k) { all.append(k) }
        UserDefaults.standard.set(all, forKey: key)
    }
    static var count: Int { (UserDefaults.standard.stringArray(forKey: key) ?? []).count }
    static func forgetAll() { UserDefaults.standard.removeObject(forKey: key) }
}

// MARK: - session controller (drives the in-process engine)

/// Owns at most one in-process DeviceManager (which runs one engine per tablet). All public methods
/// are confined to the main thread; the manager runs on a private queue and reports via the main queue.
final class SessionController: @unchecked Sendable {
    private var engine: DeviceManager?
    private(set) var state: HostState = .idle

    /// Always invoked on the main thread.
    var onState: ((HostState) -> Void)?
    var onDevices: (([DeviceStatus]) -> Void)?
    var onProblem: ((String) -> Void)?
    /// A Wi-Fi tablet asks to connect for the first time: (approval key, name).
    var onApprovalNeeded: ((String, String) -> Void)?
    /// Invoked on the main thread once the engine has fully stopped (displays and tunnels released).
    var onEnded: (() -> Void)?

    var isRunning: Bool { engine != nil }

    func start(_ e: DeviceManager) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard engine == nil else { return }
        e.onState = { [weak self] s in
            DispatchQueue.main.async { self?.apply(state: s) }
        }
        e.onDevices = { [weak self] list in
            DispatchQueue.main.async { self?.onDevices?(list) }
        }
        e.onProblem = { [weak self] msg in
            DispatchQueue.main.async { self?.onProblem?(msg) }
        }
        e.onApprovalNeeded = { [weak self] key, name in
            DispatchQueue.main.async { self?.onApprovalNeeded?(key, name) }
        }
        e.isApproved = { TabletApprovals.contains($0) }
        engine = e
        apply(state: .connecting)
        let queue = DispatchQueue(label: "com.androidfinder.mac.session", qos: .userInitiated)
        queue.async { [weak self] in
            let code = e.run()
            DispatchQueue.main.async { self?.sessionEnded(code: code) }
        }
    }

    func stop() {
        dispatchPrecondition(condition: .onQueue(.main))
        engine?.requestStop()
    }

    func approve(_ key: String) { engine?.approve(key) }
    func decline(_ key: String) { engine?.decline(key) }
    func stillNeedsApproval(_ key: String) -> Bool { engine?.stillNeedsApproval(key) ?? false }

    private func apply(state s: HostState) {
        // Late callbacks from an engine that already ended must not resurrect a running state.
        if engine == nil && s.isActive { return }
        state = s
        onState?(s)
    }

    private func sessionEnded(code: Int32) {
        engine = nil
        if state.isActive {
            state = code == 0 ? .idle : .error
            onState?(state)
        }
        onDevices?([])
        onEnded?()
    }
}

// MARK: - launch at login

/// "Start at login", off until the user turns it on: a login item for the app itself
/// (SMAppService.mainApp). It follows the app wherever it is installed, is listed in System Settings >
/// General > Login Items, and goes away when the app is deleted.
enum LoginItem {
    static var enabled: Bool { SMAppService.mainApp.status == .enabled }

    static func set(enabled on: Bool) {
        let service = SMAppService.mainApp
        do {
            if on { try service.register() } else { try service.unregister() }
        } catch {
            log("[ui] start at login \(on ? "on" : "off") failed: \(error.localizedDescription)")
        }
        // Switched off by the user in System Settings: only they can switch it back on, there.
        if on && service.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
        log("[ui] start at login: \(service.status == .enabled ? "on" : "off")")
    }
}

// MARK: - status item icon

@MainActor
private func statusIcon(for state: HostState) -> NSImage {
    let size = NSSize(width: 20, height: 18)
    let image = NSImage(size: size, flipped: false) { _ in
        NSColor.black.set()
        // Monitor body.
        let body = NSBezierPath(roundedRect: NSRect(x: 1.0, y: 6.0, width: 14.0, height: 10.5),
                                xRadius: 2.0, yRadius: 2.0)
        body.lineWidth = 1.6
        body.stroke()
        // Stand.
        let stem = NSBezierPath()
        stem.move(to: NSPoint(x: 8.0, y: 6.0))
        stem.line(to: NSPoint(x: 8.0, y: 3.4))
        stem.lineWidth = 1.6
        stem.stroke()
        NSBezierPath(roundedRect: NSRect(x: 4.6, y: 1.8, width: 6.8, height: 1.7),
                     xRadius: 0.8, yRadius: 0.8).fill()
        switch state {
        case .idle:
            break
        case .waiting, .connecting:
            let ring = NSBezierPath(ovalIn: NSRect(x: 15.0, y: 7.0, width: 3.6, height: 3.6))
            ring.lineWidth = 1.4
            ring.stroke()
        case .streaming:
            NSBezierPath(ovalIn: NSRect(x: 15.0, y: 7.0, width: 3.6, height: 3.6)).fill()
        case .error:
            let x = NSBezierPath()
            x.move(to: NSPoint(x: 15.0, y: 7.0)); x.line(to: NSPoint(x: 18.6, y: 10.6))
            x.move(to: NSPoint(x: 18.6, y: 7.0)); x.line(to: NSPoint(x: 15.0, y: 10.6))
            x.lineWidth = 1.5
            x.stroke()
        }
        return true
    }
    image.isTemplate = true   // monochrome: the system tints it for light/dark menu bars
    return image
}

// MARK: - app delegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// UserDefaults key: whether the Settings window should be reopened on the next launch.
    private static let showWindowKey = "ShowSettingsWindowAtLaunch"

    private var statusItem: NSStatusItem!
    private var statusLineItem: NSMenuItem!
    private var connectItem: NSMenuItem!
    private var disconnectItem: NSMenuItem!
    private var loginItem: NSMenuItem!

    private let controller = SessionController()
    private var settingsWC: SettingsWindowController?
    private var logWC: LogWindowController?
    private(set) var prefs = HostPrefs.load()

    /// Set by --show-window: force the Settings window open for screenshots/testing.
    private let forceShowWindow: Bool

    private var state: HostState = .idle
    private var devices: [DeviceStatus] = []
    /// Short, menu-line-friendly form of the last problem.
    private var problemSummary: String?
    /// Restart the engine once the current one has stopped (settings changed while running).
    private var restartWhenStopped = false

    init(forceShowWindow: Bool) {
        self.forceShowWindow = forceShowWindow
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The status item goes up FIRST and synchronously, so the menu bar never looks dead at login.
        buildStatusItem()
        log("[startup] status item installed t=\(startupMs())ms")

        controller.onState = { [weak self] s in self?.apply(state: s) }
        controller.onDevices = { [weak self] list in self?.apply(devices: list) }
        controller.onProblem = { [weak self] msg in self?.apply(problem: msg) }
        controller.onApprovalNeeded = { [weak self] key, name in self?.askApproval(key: key, name: name) }
        controller.onEnded = { [weak self] in
            guard let self, self.restartWhenStopped else { return }
            self.restartWhenStopped = false
            self.startSession()
        }
        apply(state: .idle)

        // The engine runs as a service: it waits for the AndroidFinder app to open on the tablet and
        // connects by itself. Nothing streams and no virtual display exists until the tablet answers.
        // The adb AndroidFinder downloaded (if any) stays current; never swapped under a streaming session.
        AdbTools.shared.startAutomaticUpdates { [weak self] in self?.state != .streaming }

        if prefs.autoConnect {
            startSession()
        }

        let remembered = UserDefaults.standard.bool(forKey: AppDelegate.showWindowKey)
        if forceShowWindow || remembered {
            showSettings()
        }
        log("[startup] done t=\(startupMs())ms autoConnect=\(prefs.autoConnect) "
            + "usb=\(prefs.useUSB) wifi=\(prefs.useWiFi) addresses=\(prefs.addressList)")
    }

    /// Quit waits (up to 3 s) for the engine to tear down, so the virtual display and adb tunnels are
    /// released cleanly instead of being cut off mid-frame.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard controller.isRunning else { return .terminateNow }
        restartWhenStopped = false
        controller.onEnded = { NSApp.reply(toApplicationShouldTerminate: true) }
        log("[ui] quit: stopping the engine")
        controller.stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    // MARK: menu bar

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = statusIcon(for: .idle)
        statusItem.button?.imagePosition = .imageOnly
        statusItem.button?.toolTip = "AndroidFinder"

        let menu = NSMenu()
        statusLineItem = NSMenuItem(title: "Idle", action: nil, keyEquivalent: "")
        statusLineItem.isEnabled = false
        menu.addItem(statusLineItem)
        menu.addItem(.separator())

        connectItem = NSMenuItem(title: "Connect", action: #selector(connectAction), keyEquivalent: "c")
        connectItem.target = self
        menu.addItem(connectItem)

        disconnectItem = NSMenuItem(title: "Disconnect", action: #selector(disconnectAction), keyEquivalent: "d")
        disconnectItem.target = self
        menu.addItem(disconnectItem)
        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let logItem = NSMenuItem(title: "Open Log", action: #selector(showLog), keyEquivalent: "l")
        logItem.target = self
        menu.addItem(logItem)

        let logFilesItem = NSMenuItem(title: "Show Log Files", action: #selector(showLogFiles), keyEquivalent: "")
        logFilesItem.target = self
        menu.addItem(logFilesItem)

        loginItem = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin), keyEquivalent: "")
        loginItem.target = self
        menu.addItem(loginItem)
        menu.addItem(.separator())

        menu.addItem(NSMenuItem(title: "Quit AndroidFinder", action: #selector(NSApplication.terminate(_:)),
                                keyEquivalent: "q"))
        menu.delegate = self
        statusItem.menu = menu
    }

    private func settingsController() -> SettingsWindowController {
        if let s = settingsWC { return s }
        let s = SettingsWindowController(prefs: prefs)
        s.onStart = { [weak self] in self?.startSession() }
        s.onStop = { [weak self] in
            log("[ui] Stop (settings window): the engine stays off until Start or Connect")
            self?.controller.stop()
        }
        s.onPrefsChanged = { [weak self] p in self?.prefsChanged(p) }
        s.onToggleLogin = { [weak self] in self?.toggleLogin() }
        s.onVisibilityChange = { [weak self] visible in
            guard self?.forceShowWindow != true else { return }
            UserDefaults.standard.set(visible, forKey: AppDelegate.showWindowKey)
        }
        settingsWC = s
        return s
    }

    private func logController() -> LogWindowController {
        if let l = logWC { return l }
        let l = LogWindowController()
        logWC = l
        return l
    }

    @objc private func connectAction() { startSession() }
    @objc private func disconnectAction() {
        log("[ui] Disconnect (menu): the engine stays off until Connect")
        controller.stop()
    }

    @objc private func toggleLogin() {
        LoginItem.set(enabled: !LoginItem.enabled)
        refreshLoginItem()
        settingsWC?.refreshLoginState()
    }

    private func refreshLoginItem() {
        loginItem.state = LoginItem.enabled ? .on : .off
    }

    /// Settings changed in the window. Connection-relevant changes restart a running engine.
    private func prefsChanged(_ p: HostPrefs) {
        let old = prefs
        prefs = p
        p.save()
        let connectionChanged = old.useUSB != p.useUSB || old.useWiFi != p.useWiFi
            || old.addresses != p.addresses || old.batterySaver != p.batterySaver
        if controller.isRunning && connectionChanged {
            log("[ui] connection settings changed; restarting the engine")
            restartWhenStopped = true
            controller.stop()
        } else if !controller.isRunning && p.autoConnect && !old.autoConnect {
            startSession()
        }
    }

    /// Start the engine, failing fast when the transport cannot work.
    private func startSession() {
        guard !controller.isRunning else { return }
        let p = prefs
        log("[ui] start: usb=\(p.useUSB) wifi=\(p.useWiFi) addresses=\(p.addressList)")
        problemSummary = nil
        settingsWC?.setProblem(nil)
        controller.start(DeviceManager(opts: p.engineOptions()))
    }

    /// First connection of a tablet: on Wi-Fi anyone on the network could run the app; on USB a phone
    /// plugged in to charge must not be switched into accessory mode unasked. Asked once per device.
    private func askApproval(key: String, name: String) {
        // Queued behind another prompt: the tablet may have connected another way meanwhile.
        guard controller.stillNeedsApproval(key) else { return }
        let alert = NSAlert()
        if key.hasPrefix("usb:") {
            alert.messageText = "Use “\(name)” as a display over USB?"
            alert.informativeText = "The Mac switches it to USB accessory mode, so it works without developer mode. "
                + "On the tablet, allow AndroidFinder to open for this USB accessory (tick “Always”). "
                + "Its touches and pen will control the Mac. You will not be asked again for this device."
        } else {
            alert.messageText = "Connect to “\(name)” on Wi-Fi?"
            alert.informativeText = "It will become an extended display of this Mac, and its touches and pen "
                + "will control the Mac. Only allow tablets you own. You will not be asked again for this tablet."
        }
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Not Now")
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn {
            TabletApprovals.add(key)
            log("[ui] tablet allowed: \(name) (\(key))")
            controller.approve(key)
        } else {
            log("[ui] tablet not allowed (until restart): \(name) (\(key))")
            controller.decline(key)
        }
    }

    @objc private func showSettings() {
        let s = settingsController()
        s.update(state: state)
        s.update(devices: devices)
        s.showWindow(nil)
        s.window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    @objc private func showLogFiles() {
        NSWorkspace.shared.open(LogFile.directory)
    }

    @objc private func showLog() {
        let l = logController()
        l.showWindow(nil)
        l.window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    // MARK: state / stats

    private func apply(state s: HostState) {
        state = s
        statusItem.button?.image = statusIcon(for: s)
        connectItem.isEnabled = !controller.isRunning
        disconnectItem.isEnabled = controller.isRunning
        disconnectItem.title = s == .waiting ? "Stop Waiting" : "Disconnect"
        if s == .streaming { problemSummary = nil }
        if !s.isActive { devices = [] }
        settingsWC?.update(state: s)
        refreshStatusLine()
    }

    private func apply(devices list: [DeviceStatus]) {
        devices = list
        settingsWC?.update(devices: list)
        refreshStatusLine()
    }

    private func apply(problem msg: String) {
        for line in msg.split(separator: "\n", omittingEmptySubsequences: false) { log("[ui] \(line)") }
        let lower = msg.lowercased()
        if lower.contains("adb") {
            problemSummary = "adb not found — download it in Settings…"
        } else if lower.contains("screen recording") {
            problemSummary = "Screen Recording not allowed"
        } else if lower.contains("accessibility") {
            problemSummary = "Accessibility not allowed — touch disabled"
        } else {
            problemSummary = msg.split(separator: "\n").first.map(String.init) ?? "Error"
        }
        settingsWC?.setProblem(msg)
        refreshStatusLine()
    }

    private func refreshStatusLine() {
        if let problem = problemSummary {
            statusLineItem.title = (state == .streaming ? "Warning: " : "Error: ") + problem
            return
        }
        let streaming = devices.filter { $0.state == .streaming }
        if streaming.count == 1, let d = streaming.first, let s = d.stats, s.streamW > 0 {
            statusLineItem.title = "\(d.name) · \(s.streamW)×\(s.streamH) @ \(s.fps) · \(Int(s.ackP50Ms.rounded())) ms"
        } else if streaming.count > 1 {
            statusLineItem.title = "Streaming to \(streaming.count) tablets"
        } else {
            statusLineItem.title = state.label
        }
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) { refreshLoginItem() }
}

// MARK: - log text view

@MainActor
private func makeLogTextView() -> (NSScrollView, NSTextView) {
    let tv = NSTextView()
    tv.isEditable = false
    tv.isSelectable = true
    tv.isRichText = false
    tv.drawsBackground = true
    tv.backgroundColor = .textBackgroundColor
    tv.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
    tv.isVerticallyResizable = true
    tv.isHorizontallyResizable = false
    tv.autoresizingMask = [.width]
    tv.minSize = NSSize(width: 0, height: 0)
    tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    tv.textContainer?.widthTracksTextView = true
    tv.textContainerInset = NSSize(width: 4, height: 4)

    let scroll = NSScrollView()
    scroll.documentView = tv
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.borderType = .bezelBorder
    scroll.drawsBackground = true
    scroll.translatesAutoresizingMaskIntoConstraints = false
    return (scroll, tv)
}

@MainActor
private func appendLog(_ chunk: String, to tv: NSTextView) {
    guard let storage = tv.textStorage else { return }
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
        .foregroundColor: NSColor.textColor,
    ]
    storage.append(NSAttributedString(string: chunk + "\n", attributes: attrs))
    tv.scrollToEndOfDocument(nil)
}

// MARK: - settings window

@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate {
    private var prefs: HostPrefs

    // Left column: settings.
    private var usbCheck: NSButton!
    private var wifiCheck: NSButton!
    private var addressesField: NSTextField!
    private var autoConnectCheck: NSButton!
    private var loginCheck: NSButton!
    private var adbField: NSTextField!
    private var adbButton: NSButton!
    private var adbStatus: NSTextField!
    private var adbObserver: NSObjectProtocol?
    private var textSizePopup: NSPopUpButton!
    private var textSizeObserver: NSObjectProtocol?
    private var batteryCheck: NSButton!
    private var forgetButton: NSButton!
    private var discoveredLabel: NSTextField!

    // Right column: status.
    private var startButton: NSButton!
    private var stopButton: NSButton!
    private var problemLabel: NSTextField!
    private var stateLabel: NSTextField!
    /// One block per tablet: name, connection, state, and its stream numbers.
    private var devicesLabel: NSTextField!
    private var logTextView: NSTextView!
    private var discoveryObserver: UUID?

    /// Called on the main thread when the window is shown or closed.
    var onVisibilityChange: ((Bool) -> Void)?
    var onStart: (() -> Void)?
    var onStop: (() -> Void)?
    var onPrefsChanged: ((HostPrefs) -> Void)?
    var onToggleLogin: (() -> Void)?

    init(prefs: HostPrefs) {
        self.prefs = prefs
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1020, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false)
        window.title = "AndroidFinder"
        window.setFrameAutosaveName("AndroidFinderSettings")
        window.minSize = NSSize(width: 980, height: 560)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildUI()
        load(prefs)
        window.center()
        window.initialFirstResponder = usbCheck
        let history = LogCenter.shared.subscribe { [weak self] chunk in
            guard let self, let tv = self.logTextView else { return }
            appendLog(chunk, to: tv)
        }
        if !history.isEmpty { appendLog(history.joined(separator: "\n"), to: logTextView) }
        discoveryObserver = TabletDiscovery.shared.addObserver { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.refreshDiscovered() } }
        }
        adbObserver = NotificationCenter.default.addObserver(forName: AdbTools.changed, object: nil, queue: .main) {
            [weak self] _ in MainActor.assumeIsolated { self?.refreshAdb() }
        }
        textSizeObserver = NotificationCenter.default.addObserver(forName: TextSize.changed, object: nil, queue: .main) {
            [weak self] _ in MainActor.assumeIsolated { self?.refreshTextSize() }
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        onVisibilityChange?(true)
        refreshLoginState()
        refreshDiscovered()
        refreshAdb()
        refreshTextSize()
    }

    private func refreshTextSize() {
        textSizePopup.selectItem(at: TextSize.allCases.firstIndex(of: TextSize.current) ?? 0)
    }

    @objc private func textSizeChosen() {
        let size = TextSize.allCases[textSizePopup.indexOfSelectedItem]
        log("[ui] text size on tablets: \(size.title)")
        VirtualDisplay.setTextSize(size)
    }

    func windowWillClose(_ notification: Notification) {
        onVisibilityChange?(false)
    }

    // MARK: form <-> prefs

    private func load(_ p: HostPrefs) {
        usbCheck.state = p.useUSB ? .on : .off
        wifiCheck.state = p.useWiFi ? .on : .off
        addressesField.stringValue = p.addresses
        autoConnectCheck.state = p.autoConnect ? .on : .off
        batteryCheck.state = p.batterySaver ? .on : .off
        updateVisibility()
    }

    private func formPrefs() -> HostPrefs {
        var p = prefs
        p.useUSB = usbCheck.state == .on
        p.useWiFi = wifiCheck.state == .on
        p.addresses = addressesField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        p.autoConnect = autoConnectCheck.state == .on
        p.batterySaver = batteryCheck.state == .on
        return p
    }

    @objc private func formChanged() {
        let p = formPrefs()
        prefs = p
        updateVisibility()
        onPrefsChanged?(p)
    }

    @objc private func forgetApprovals() {
        TabletApprovals.forgetAll()
        log("[ui] forgot every allowed tablet (they will ask again)")
        updateVisibility()
    }

    private func updateVisibility() {
        discoveredLabel.isHidden = wifiCheck.state != .on
        let n = TabletApprovals.count
        forgetButton.title = n == 0 ? "No tablets allowed yet" : "Forget allowed tablets (\(n))"
        forgetButton.isEnabled = n > 0
        refreshDiscovered()
    }

    private func refreshDiscovered() {
        guard !discoveredLabel.isHidden else { return }
        let names = TabletDiscovery.shared.names
        discoveredLabel.stringValue = names.isEmpty
            ? "No tablet found on this network yet (open AndroidFinder on the tablet)."
            : "On this Wi-Fi: " + names.joined(separator: ", ")
    }

    func refreshLoginState() {
        loginCheck.state = LoginItem.enabled ? .on : .off
    }

    @objc private func loginToggled() { onToggleLogin?() }

    // MARK: live updates

    func update(state s: HostState) {
        stateLabel.stringValue = s.label
        startButton.isEnabled = !s.isActive
        stopButton.isEnabled = s.isActive
        stopButton.title = s == .waiting ? "Stop Waiting" : "Stop"
        if !s.isActive { devicesLabel.stringValue = "No tablet connected." }
    }

    func update(devices list: [DeviceStatus]) {
        let streaming = list.filter { $0.state == .streaming }.count
        if streaming > 1 { stateLabel.stringValue = "Streaming to \(streaming) tablets" }
        guard !list.isEmpty else {
            devicesLabel.stringValue = "No tablet connected. Open AndroidFinder on a tablet (USB or Wi-Fi)."
            return
        }
        devicesLabel.stringValue = list.map { d -> String in
            var head = "● \(d.name) — \(d.transport) — \(d.state == .waiting ? "waiting for the app" : d.state.label)"
            guard d.state == .streaming, let s = d.stats, s.streamW > 0 else { return head }
            let q = ["balanced": "Balanced", "high": "High", "max": "Maximum"][s.quality] ?? s.quality
            head += "\n   \(s.streamW)×\(s.streamH) @ \(s.fps) · \(s.codecName.isEmpty ? "?" : s.codecName) · \(q)"
            head += String(format: "\n   shown %.0f/s · round trip %.0f / %.0f ms · encode %.1f ms",
                           s.acksPerSec, s.ackP50Ms, s.ackP95Ms, s.encodeAvgMs)
            if s.decodeAvgMs > 0 { head += String(format: " · decode %.1f ms", s.decodeAvgMs) }
            head += String(format: "\n   %.1f Mbit/s · dropped %d (%d/s) · up %d:%02d",
                           s.actualMbps, s.droppedSourceTotal, s.droppedSource, Int(s.uptime) / 60, Int(s.uptime) % 60)
            return head
        }.joined(separator: "\n\n")
    }

    func setProblem(_ message: String?) {
        let text = message ?? ""
        problemLabel.stringValue = text
        problemLabel.isHidden = text.isEmpty
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, field === adbField else { return }
        UserDefaults.standard.set(adbField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                                  forKey: USBForward.adbPathDefaultsKey)
        refreshAdb()
    }

    /// Which adb is used, and the Download / Update button for the copy AndroidFinder manages.
    private func refreshAdb() {
        let tools = AdbTools.shared
        let path = USBForward.resolvedAdbPath()
        let managed = path == AdbTools.managedAdbPath
        if let a = tools.activity {
            adbStatus.stringValue = a
        } else if let e = tools.lastError {
            adbStatus.stringValue = "Failed: \(e)"
        } else if managed, let v = tools.installedVersion {
            adbStatus.stringValue = tools.updateAvailable.map { "adb \(v) · \($0.version) available" }
                ?? "adb \(v), downloaded and kept up to date by AndroidFinder"
        } else if let path {
            adbStatus.stringValue = "Using \(path)"
        } else {
            adbStatus.stringValue = "Not installed. Only needed for tablets with USB debugging on."
        }
        // An adb the user installed themselves is theirs to update.
        adbButton.isHidden = path != nil && !managed
        adbButton.isEnabled = tools.activity == nil
        adbButton.title = !managed ? "Download adb…"
            : tools.updateAvailable.map { "Update to \($0.version)" } ?? "Check for Updates"
    }

    @objc private func adbTapped() {
        let tools = AdbTools.shared
        if !tools.licenseAccepted {
            let alert = NSAlert()
            alert.messageText = "Download adb from Google?"
            alert.informativeText = "AndroidFinder downloads Android SDK Platform-Tools (about 17 MB) from "
                + "dl.google.com and keeps it up to date. adb is only needed for tablets connected with USB "
                + "debugging on.\n\nBy downloading you agree to the Android Software Development Kit License Agreement."
            alert.addButton(withTitle: "Agree and Download")
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Read the License")
            switch alert.runModal() {
            case .alertFirstButtonReturn: tools.licenseAccepted = true
            case .alertThirdButtonReturn: NSWorkspace.shared.open(AdbTools.termsURL); return
            default: return
            }
        }
        tools.downloadOrUpdate()
    }

    /// Text fields commit on Return / focus loss, so typing an IP does not restart the engine per key.
    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, field !== adbField else { return }
        formChanged()
    }

    // MARK: build

    private func buildUI() {
        guard let content = window?.contentView else { return }

        // ---------- left column ----------
        usbCheck = NSButton(checkboxWithTitle: "USB cable", target: self, action: #selector(formChanged))
        usbCheck.toolTip = "Tablets plugged into this Mac. No developer mode needed: the Mac switches the tablet to "
            + "USB accessory mode (asked once per device). With USB debugging on, adb is used when accessory mode is unavailable."
        wifiCheck = NSButton(checkboxWithTitle: "Wi-Fi (this network)", target: self, action: #selector(formChanged))
        wifiCheck.toolTip = "Tablets running AndroidFinder on this network. No developer mode needed."

        addressesField = makeField("", width: 240)
        addressesField.alignment = .left
        addressesField.placeholderString = "optional: 192.168.1.20, 192.168.1.21"
        addressesField.delegate = self

        autoConnectCheck = NSButton(checkboxWithTitle: "Connect when a tablet app opens",
                                    target: self, action: #selector(formChanged))
        loginCheck = NSButton(checkboxWithTitle: "Start AndroidFinder at login",
                              target: self, action: #selector(loginToggled))
        batteryCheck = NSButton(checkboxWithTitle: "Save power on battery", target: self, action: #selector(formChanged))
        batteryCheck.toolTip = "On battery: hardware encoding in its power-saving mode (+10–20 ms), "
            + "and a hint to tablets using AV1 to switch to HEVC or H.264."
        forgetButton = NSButton(title: "Forget allowed tablets", target: self, action: #selector(forgetApprovals))
        forgetButton.bezelStyle = .rounded
        forgetButton.controlSize = .small

        adbField = makeField("", width: 240)
        adbField.alignment = .left
        adbField.placeholderString = "blank = automatic"
        adbField.stringValue = UserDefaults.standard.string(forKey: USBForward.adbPathDefaultsKey) ?? ""
        adbField.delegate = self
        adbButton = NSButton(title: "Download adb…", target: self, action: #selector(adbTapped))
        adbButton.bezelStyle = .rounded
        adbButton.controlSize = .small
        adbStatus = NSTextField(wrappingLabelWithString: "")
        adbStatus.font = .systemFont(ofSize: 11)
        adbStatus.textColor = .secondaryLabelColor
        adbStatus.preferredMaxLayoutWidth = 320
        let adbBox = NSStackView(views: [adbButton, adbStatus])
        adbBox.orientation = .vertical
        adbBox.alignment = .leading
        adbBox.spacing = 4

        let connectionGrid = NSGridView(views: [
            [makeCaption("Find tablets"), usbCheck],
            [NSGridCell.emptyContentView, wifiCheck],
            [makeCaption("Addresses"), addressesField],
            [NSGridCell.emptyContentView, autoConnectCheck],
            [NSGridCell.emptyContentView, loginCheck],
            [makeCaption("Battery"), batteryCheck],
            [makeCaption("Allowed tablets"), forgetButton],
            [makeCaption("adb (optional)"), adbField],
            [NSGridCell.emptyContentView, adbBox],
        ])
        styleGrid(connectionGrid, captionWidth: 110)

        // Each tablet owns its display settings; the Mac only decides how big it draws on them.
        textSizePopup = NSPopUpButton(frame: .zero, pullsDown: false)
        textSizePopup.addItems(withTitles: TextSize.allCases.map(\.title))
        textSizePopup.target = self
        textSizePopup.action = #selector(textSizeChosen)
        textSizePopup.toolTip = "How big the Mac draws text and windows on the tablets. The picture keeps "
            + "the tablet's resolution: 200 % is drawn at exactly 2× (like a Retina screen), the others are "
            + "drawn at 2× and scaled to fit. Also in System Settings > Displays."
        let textSizeGrid = NSGridView(views: [[makeCaption("Text size"), textSizePopup]])
        styleGrid(textSizeGrid, captionWidth: 110)
        let displayNote = NSTextField(wrappingLabelWithString:
            "Every tablet running AndroidFinder becomes its own extended display. Resolution, refresh rate, "
            + "codec and quality are chosen in the app on each tablet; the Mac follows them. Wi-Fi works "
            + "without developer mode; a new Wi-Fi tablet is connected only after you allow it.")
        displayNote.textColor = .secondaryLabelColor
        displayNote.preferredMaxLayoutWidth = 440
        discoveredLabel = NSTextField(wrappingLabelWithString: "")
        discoveredLabel.textColor = .secondaryLabelColor
        discoveredLabel.preferredMaxLayoutWidth = 440
        let displayBox = NSStackView(views: [textSizeGrid, displayNote, discoveredLabel])
        displayBox.orientation = .vertical
        displayBox.alignment = .leading
        displayBox.spacing = 8

        let leftStack = NSStackView(views: [makeSectionTitle("CONNECTION"), connectionGrid,
                                            makeSectionTitle("DISPLAYS"), displayBox])
        leftStack.orientation = .vertical
        leftStack.alignment = .leading
        leftStack.spacing = 12
        leftStack.setCustomSpacing(22, after: connectionGrid)

        // ---------- right column ----------
        problemLabel = NSTextField(wrappingLabelWithString: "")
        problemLabel.textColor = .systemRed
        problemLabel.font = .systemFont(ofSize: 11)
        problemLabel.isHidden = true
        problemLabel.maximumNumberOfLines = 6
        problemLabel.preferredMaxLayoutWidth = 440

        stateLabel = makeValueLabel("Idle")
        devicesLabel = NSTextField(wrappingLabelWithString: "No tablet connected.")
        devicesLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize - 1, weight: .regular)
        devicesLabel.preferredMaxLayoutWidth = 440
        let stateRow = NSStackView(views: [makeCaption("State"), stateLabel])
        stateRow.orientation = .horizontal
        stateRow.spacing = 12

        let (scroll, tv) = makeLogTextView()
        logTextView = tv

        startButton = NSButton(title: "Connect", target: self, action: #selector(startTapped))
        startButton.bezelStyle = .rounded
        startButton.keyEquivalent = "\r"
        stopButton = NSButton(title: "Stop", target: self, action: #selector(stopTapped))
        stopButton.bezelStyle = .rounded
        stopButton.isEnabled = false
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttonsRow = NSStackView(views: [spacer, startButton, stopButton])
        buttonsRow.orientation = .horizontal
        buttonsRow.spacing = 10

        let rightStack = NSStackView(views: [problemLabel, makeSectionTitle("STATUS"), stateRow, devicesLabel, scroll, buttonsRow])
        rightStack.orientation = .vertical
        rightStack.alignment = .leading
        rightStack.spacing = 10

        leftStack.translatesAutoresizingMaskIntoConstraints = false
        rightStack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(leftStack)
        content.addSubview(rightStack)
        NSLayoutConstraint.activate([
            leftStack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            leftStack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            leftStack.widthAnchor.constraint(equalToConstant: 460),
            rightStack.leadingAnchor.constraint(equalTo: leftStack.trailingAnchor, constant: 28),
            rightStack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            rightStack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            rightStack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            devicesLabel.widthAnchor.constraint(equalTo: rightStack.widthAnchor),
            problemLabel.widthAnchor.constraint(equalTo: rightStack.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: rightStack.widthAnchor),
            buttonsRow.widthAnchor.constraint(equalTo: rightStack.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 180),
        ])
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        scroll.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    }

    private func styleGrid(_ g: NSGridView, captionWidth: CGFloat) {
        g.rowSpacing = 8
        g.columnSpacing = 12
        g.column(at: 0).xPlacement = .leading
        g.column(at: 0).width = captionWidth
        g.column(at: 1).xPlacement = .leading
        g.rowAlignment = .firstBaseline
        g.setContentHuggingPriority(.defaultHigh, for: .horizontal)
    }

    private func makeSectionTitle(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = .systemFont(ofSize: 11, weight: .semibold)
        l.textColor = .secondaryLabelColor
        return l
    }

    private func makeCaption(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.alignment = .left
        l.textColor = .secondaryLabelColor
        return l
    }

    private func makeValueLabel(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        l.lineBreakMode = .byTruncatingTail
        return l
    }

    private func makeField(_ value: String, width: CGFloat) -> NSTextField {
        let f = NSTextField(string: value)
        f.translatesAutoresizingMaskIntoConstraints = false
        f.widthAnchor.constraint(equalToConstant: width).isActive = true
        return f
    }

    @objc private func startTapped() {
        // Commit any field still being edited, then start.
        window?.makeFirstResponder(nil)
        onStart?()
    }

    @objc private func stopTapped() {
        onStop?()
    }
}

// MARK: - log window

@MainActor
final class LogWindowController: NSWindowController {
    private var textView: NSTextView!

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 460),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false)
        window.title = "AndroidFinder Log"
        window.setFrameAutosaveName("AndroidFinderLog")
        super.init(window: window)

        guard let content = window.contentView else { return }
        let (scroll, tv) = makeLogTextView()
        textView = tv
        content.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
        ])
        window.center()

        let history = LogCenter.shared.subscribe { [weak self] chunk in
            guard let self, let tv = self.textView else { return }
            appendLog(chunk, to: tv)
        }
        if !history.isEmpty { appendLog(history.joined(separator: "\n"), to: tv) }
    }

    required init?(coder: NSCoder) { fatalError("not used") }
}
