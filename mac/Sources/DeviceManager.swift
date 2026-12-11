//
//  DeviceManager.swift — every tablet the Mac can reach, one StreamHost engine each.
//
//  Discovery is event-driven, so an idle Mac does not keep spawning processes:
//    * USB: IOKit notifications for Android devices, switched (once approved) into USB accessory mode
//      (no developer mode); plus one long-lived `adb track-devices` for tablets with USB debugging on;
//    * Wi-Fi: Bonjour `_androidfinder._tcp` with the tablet's `id` in the TXT record;
//    * fixed addresses typed by the user (or given on the command line).
//
//  Rules (PROTOCOL.md): one engine (connection + virtual display) per tablet; a tablet seen on USB
//  and on Wi-Fi is connected once; a Wi-Fi tablet the user has not approved is not connected.
//

import Foundation
import Network

// MARK: - Wi-Fi discovery

struct DiscoveredTablet: Equatable {
    /// Bonjour service name (the tablet's device name, made unique by mDNS).
    let name: String
    /// HELLO deviceId, from the TXT record (nil for older apps).
    let deviceId: String?
}

/// Tablets advertising `_androidfinder._tcp` (the app registers it while accepting connections).
final class TabletDiscovery: @unchecked Sendable {
    static let shared = TabletDiscovery()

    private let lock = NSLock()
    private var browser: NWBrowser?
    private var tablets: [DiscoveredTablet] = []
    private var observers: [UUID: ([DiscoveredTablet]) -> Void] = [:]
    private var cache: [String: (endpoint: (String, UInt16), at: Date)] = [:]
    /// Last TXT `id` seen per service name: a service is listed once per network interface and,
    /// while it is being withdrawn, briefly without its TXT record — that must not look like a new tablet.
    private var knownIds: [String: String] = [:]

    var current: [DiscoveredTablet] { start(); lock.lock(); defer { lock.unlock() }; return tablets }
    var names: [String] { current.map(\.name) }

    /// `handler` runs on the discovery queue whenever the set of visible tablets changes.
    func addObserver(_ handler: @escaping ([DiscoveredTablet]) -> Void) -> UUID {
        start()
        let id = UUID()
        lock.lock(); observers[id] = handler; lock.unlock()
        return id
    }

    func removeObserver(_ id: UUID) {
        lock.lock(); observers[id] = nil; lock.unlock()
    }

    private func start() {
        lock.lock(); defer { lock.unlock() }
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_androidfinder._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            self.lock.lock()
            var byName: [String: String?] = [:]
            for r in results {
                guard case let .service(name, _, _, _) = r.endpoint else { continue }
                var id: String?
                if case let .bonjour(txt) = r.metadata { id = txt["id"]?.lowercased() }
                if let id { self.knownIds[name] = id }
                if byName[name] == nil || id != nil { byName[name] = id }
            }
            let found = byName.map { name, id in DiscoveredTablet(name: name, deviceId: id ?? self.knownIds[name]) }
                .sorted { $0.name < $1.name }
            self.tablets = found
            let handlers = Array(self.observers.values)
            self.lock.unlock()
            for h in handlers { h(found) }
        }
        b.start(queue: DispatchQueue(label: "androidfinder.discovery"))
        browser = b
    }

    /// The tablet's IPv4 address (blocking, up to ~2.5 s; cached 10 s). Called from engine threads.
    func resolve(name: String) -> (String, UInt16)? {
        lock.lock()
        if let c = cache[name], Date().timeIntervalSince(c.at) < 10 { lock.unlock(); return c.endpoint }
        lock.unlock()
        let resolver = BonjourResolver()
        let service = NetService(domain: "local.", type: "_androidfinder._tcp.", name: name)
        service.delegate = resolver
        service.schedule(in: .current, forMode: .default)
        service.resolve(withTimeout: 2)
        let deadline = Date().addingTimeInterval(2.5)
        while !resolver.done && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        service.stop()
        service.remove(from: .current, forMode: .default)
        guard let ep = resolver.result else { return nil }
        lock.lock(); cache[name] = (ep, Date()); lock.unlock()
        return ep
    }
}

private final class BonjourResolver: NSObject, NetServiceDelegate {
    var result: (String, UInt16)?
    var done = false

    func netServiceDidResolveAddress(_ sender: NetService) {
        for data in sender.addresses ?? [] {
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let ok = data.withUnsafeBytes { raw -> Bool in
                guard let sa = raw.baseAddress?.assumingMemoryBound(to: sockaddr.self) else { return false }
                guard sa.pointee.sa_family == sa_family_t(AF_INET) else { return false }   // IPv4 first
                return getnameinfo(sa, socklen_t(data.count), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
            }
            if ok { result = (String(cString: host), UInt16(sender.port)); break }
        }
        done = true
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) { done = true }
}

// MARK: - USB discovery

/// `adb track-devices`: one long-lived adb process that prints the device list whenever it changes
/// (4 hex digits of length, then "serial<TAB>state" lines). Restarted with back-off if adb exits.
final class UsbWatcher: @unchecked Sendable {
    /// Serials in state `device` (authorised), on the watcher thread.
    var onChange: (([String]) -> Void)?
    var onProblem: ((String) -> Void)?

    private let lock = NSCondition()
    private var running = false
    private var process: Process?

    func start() {
        lock.lock(); running = true; lock.unlock()
        let t = Thread { [self] in loop() }
        t.name = "androidfinder.usb-watcher"
        t.start()
    }

    func stop() {
        lock.lock()
        running = false
        let p = process
        lock.broadcast()
        lock.unlock()
        if let p, p.isRunning { p.terminate() }
    }

    private var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    private func sleep(_ seconds: Double) {
        lock.lock()
        if running { _ = lock.wait(until: Date().addingTimeInterval(seconds)) }
        lock.unlock()
    }

    private func loop() {
        var backoff = 2.0
        var reportedMissing = false
        while isRunning {
            guard let path = USBForward.resolvedAdbPath() else {
                if !reportedMissing { onProblem?(USBForward.missingAdbMessage()); reportedMissing = true }
                sleep(30)
                continue
            }
            reportedMissing = false
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = ["track-devices"]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { sleep(backoff); backoff = min(30, backoff * 2); continue }
            lock.lock(); process = p; lock.unlock()
            let fh = out.fileHandleForReading
            var gotList = false
            while true {
                let head = fh.readData(ofLength: 4)
                guard head.count == 4, let len = Int(String(decoding: head, as: UTF8.self), radix: 16) else { break }
                let body = len > 0 ? fh.readData(ofLength: len) : Data()
                guard body.count == len else { break }
                var ready: [String] = []
                for line in String(decoding: body, as: UTF8.self).split(separator: "\n") {
                    let parts = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
                    if parts.count >= 2, parts[1] == "device" { ready.append(String(parts[0])) }
                }
                gotList = true
                backoff = 2
                onChange?(ready.sorted())
            }
            p.waitUntilExit()
            lock.lock(); process = nil; lock.unlock()
            onChange?([])
            if !isRunning { break }
            if !gotList { backoff = min(30, backoff * 2) }
            sleep(backoff)
        }
    }
}

// MARK: - manager

/// One row of the Mac UI: a tablet and what its engine is doing.
struct DeviceStatus {
    let key: String
    var name: String
    var transport: String
    var state: HostState
    var stats: StatsSnapshot?
}

final class DeviceManager: @unchecked Sendable {
    /// Aggregate: streaming if any tablet streams, waiting while looking for tablets.
    var onState: ((HostState) -> Void)?
    /// Every tablet the manager is working with, after any change.
    var onDevices: (([DeviceStatus]) -> Void)?
    var onProblem: ((String) -> Void)?
    /// A tablet nobody has approved yet: (approval key, name). Wi-Fi keys are the deviceId or
    /// "name:<bonjour name>"; USB keys are "usb:<serial>" (switching a device into accessory mode).
    /// Asked once per key per run; answer with approve(_:) or decline(_:).
    var onApprovalNeeded: ((String, String) -> Void)?
    var isApproved: (String) -> Bool = { _ in true }

    private let opts: HostOptions
    private let lock = NSCondition()
    private var stopping = false
    private var usbSerials: [String] = []
    /// Android USB devices (IOKit), for accessory mode.
    private var androidUsb: [AndroidUsbDevice] = []
    /// Switch requests per device (registry ID; a re-enumerated device is a new entry). A device still
    /// there 5 s after a request did not switch (e.g. the tablet was busy): asked again, 3 times at most.
    private var switchAttempts: [UInt64: Int] = [:]
    private var switchPending: Set<UInt64> = []
    private var wifiTablets: [DiscoveredTablet] = []
    private var asked: Set<String> = []
    private var declined: Set<String> = []
    private var finished: Set<String> = []   // CLI: tablets that already had their one session
    private var finishedIds: Set<String> = []   // CLI: their deviceIds (not to be reached again by Wi-Fi)
    private var exitCode: Int32 = 0

    private final class Entry {
        let host: StreamHost
        let port: Int
        var name: String
        var deviceId: String?
        var state: HostState = .waiting
        var stats: StatsSnapshot?
        init(host: StreamHost, port: Int) { self.host = host; self.port = port; name = host.deviceName }
    }
    private var engines: [String: Entry] = [:]
    private let usb = UsbWatcher()
    private let accessories = AndroidUsbWatcher()
    private var discoveryObserver: UUID?

    init(opts: HostOptions) {
        self.opts = opts
    }

    /// Blocks until requestStop() (service) or, on the command line, until every tablet found has
    /// had its session. Returns the worst engine exit code.
    @discardableResult
    func run() -> Int32 {
        let sources = [opts.useUSB ? "USB" : nil, opts.useWiFi ? "Wi-Fi" : nil,
                       opts.addresses.isEmpty ? nil : opts.addresses.joined(separator: ", ")].compactMap { $0 }
        log("=== AndroidFinder: looking for tablets (\(sources.joined(separator: " + "))) ===")
        TabletSpeaker.removeLeftovers()   // sound outputs of tablets from a run that crashed
        onState?(.waiting)
        if opts.useUSB {
            usb.onChange = { [weak self] serials in self?.usbChanged(serials) }
            usb.onProblem = { [weak self] msg in
                // adb is optional once accessory mode is available.
                if self?.opts.useAccessory != true { self?.onProblem?(msg) } else { log("USB: \(msg.split(separator: "\n").first ?? "")") }
            }
            usb.start()
            if opts.useAccessory {
                accessories.onChange = { [weak self] list in self?.androidUsbChanged(list) }
                accessories.start()
            }
        }
        if opts.useWiFi {
            discoveryObserver = TabletDiscovery.shared.addObserver { [weak self] found in self?.wifiChanged(found) }
            wifiChanged(TabletDiscovery.shared.current)
        }
        reconcile()

        lock.lock()
        while !stopping && !(opts.service == false && cliDone) {
            lock.wait()
        }
        lock.unlock()

        usb.stop()
        accessories.stop()
        if let id = discoveryObserver { TabletDiscovery.shared.removeObserver(id) }
        lock.lock()
        let running = Array(engines.values)
        lock.unlock()
        for e in running { e.host.requestStop() }
        lock.lock()
        let deadline = Date().addingTimeInterval(5)
        while !engines.isEmpty && Date() < deadline { _ = lock.wait(until: deadline) }
        let code = exitCode
        lock.unlock()
        onState?(code == 0 ? .idle : .error)
        log("stopped looking for tablets")
        return code
    }

    func requestStop() {
        lock.lock(); stopping = true; lock.broadcast(); lock.unlock()
    }

    /// The user allowed this Wi-Fi tablet (the caller has stored it; isApproved now says yes).
    func approve(_ key: String) {
        lock.lock(); declined.remove(key); lock.unlock()
        reconcile()
    }

    /// The user said no: do not ask again until the app is restarted.
    func decline(_ key: String) {
        lock.lock(); declined.insert(key); lock.unlock()
    }

    // MARK: inputs

    private func usbChanged(_ serials: [String]) {
        lock.lock(); usbSerials = serials; lock.unlock()
        reconcile()
    }

    private func wifiChanged(_ found: [DiscoveredTablet]) {
        lock.lock(); wifiTablets = found; lock.unlock()
        reconcile()
    }

    /// CLI: everything found so far has finished and nothing is running.
    private var cliDone: Bool { !finished.isEmpty && engines.isEmpty }

    static func approvalKey(for t: DiscoveredTablet) -> String { t.deviceId ?? "name:\(t.name)" }

    // MARK: reconcile

    /// Start an engine for every tablet that should have one; stop engines whose tablet is gone
    /// (only between sessions: a live stream is never cut because discovery blinked).
    private func reconcile() {
        var toStart: [(TabletTarget, Int)] = []
        var toStop: [StreamHost] = []
        var approvals: [(String, String)] = []

        lock.lock()
        if stopping { lock.unlock(); return }
        var wanted: [String: TabletTarget] = [:]
        var toSwitch: [UInt64] = []
        if opts.useUSB {
            let accessorySerials = Set(androidUsb.filter(\.isAccessory).map(\.serial))
            if opts.useAccessory {
                for d in androidUsb {
                    let key = "usb:\(d.serial)"
                    if d.isAccessory {
                        // Already in accessory mode: connect (once the user allowed this device).
                        if isApproved(key) { wanted[TabletTarget.accessory(serial: d.serial).key] = .accessory(serial: d.serial) }
                        else if !asked.contains(key) && !declined.contains(key) { asked.insert(key); approvals.append((key, Self.usbLabel(d))) }
                        continue
                    }
                    guard !accessorySerials.contains(d.serial) else { continue }
                    // A device streaming through adb right now is left alone: switching re-enumerates it.
                    if let e = engines[TabletTarget.usb(serial: d.serial).key], e.state == .streaming || e.state == .connecting { continue }
                    if !isApproved(key) {
                        if !asked.contains(key) && !declined.contains(key) { asked.insert(key); approvals.append((key, Self.usbLabel(d))) }
                        continue
                    }
                    if !switchPending.contains(d.registryID) && switchAttempts[d.registryID, default: 0] < 3 {
                        switchPending.insert(d.registryID)
                        switchAttempts[d.registryID, default: 0] += 1
                        toSwitch.append(d.registryID)
                    }
                }
            }
            // adb (developer mode) for tablets the accessory path does not already reach.
            for s in usbSerials where !accessorySerials.contains(s) { wanted[TabletTarget.usb(serial: s).key] = .usb(serial: s) }
        }
        for a in opts.addresses {
            let t = Self.addressTarget(a, defaultPort: opts.tabletPort)
            wanted[t.key] = t
        }
        if opts.useWiFi {
            // A tablet another engine is connected to (USB, a typed address) is not connected a second
            // time: one connection and one display per tablet. Only a live connection claims it: an
            // engine merely waiting (e.g. the cable in accessory mode while the tablet is set to use
            // Wi-Fi) must not keep the tablet off Wi-Fi. Which link wins is the tablet's choice.
            var claimedIds = finishedIds
            for e in engines.values where e.state == .connecting || e.state == .streaming {
                if let id = e.deviceId { claimedIds.insert(id) }
            }
            for t in wifiTablets {
                let target = TabletTarget.bonjour(name: t.name)
                if let id = t.deviceId, claimedIds.contains(id), engines[target.key]?.deviceId != id { continue }
                let key = Self.approvalKey(for: t)
                if !isApproved(key) {
                    if !asked.contains(key) && !declined.contains(key) {
                        asked.insert(key)
                        approvals.append((key, t.name))
                    }
                    continue
                }
                wanted[target.key] = target
            }
        }
        for (key, target) in wanted where engines[key] == nil && !finished.contains(key) {
            let port: Int
            if case .usb = target {
                let used = Set(engines.values.map(\.port))
                port = (opts.usbBasePort...).first { !used.contains($0) }!
            } else {
                port = 0
            }
            toStart.append((target, port))
        }
        for (key, e) in engines where wanted[key] == nil && (e.state == .waiting || !e.state.isActive) {
            toStop.append(e.host)
        }
        lock.unlock()

        for h in toStop { h.requestStop() }
        for (target, port) in toStart { startEngine(target, port: port) }
        for id in toSwitch {
            DispatchQueue.global().async { [weak self] in
                // Refused (e.g. macOS still setting the device up after a wake: exclusive access):
                // try again soon, before adb (if USB debugging is on) takes the tablet. Accepted: the
                // device re-enumerates as an accessory within a few seconds, or did not switch.
                let asked = AndroidAccessory.switchToAccessory(registryID: id)
                if asked { log("USB: asked device \(id) to switch to accessory mode (it reconnects as an accessory)") }
                DispatchQueue.global().asyncAfter(deadline: .now() + (asked ? 5 : 1)) {
                    guard let self else { return }
                    self.lock.lock(); self.switchPending.remove(id); self.lock.unlock()
                    self.reconcile()
                }
            }
        }
        // Ask after a few seconds: a tablet plugged in by USB also advertises on Wi-Fi, and its USB
        // connection usually identifies it (HELLO) just after Bonjour finds it — no prompt needed then.
        for (key, name) in approvals {
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [weak self] in
                self?.askIfStillNeeded(key, name)
            }
        }
    }

    private func askIfStillNeeded(_ key: String, _ name: String) {
        if stillNeedsApproval(key) { onApprovalNeeded?(key, name) }
    }

    /// Whether a prompt for this key is still worth showing: the device is still there, unapproved and
    /// not reached another way. The GUI asks again right before showing a prompt that was queued
    /// behind another one (a tablet's USB prompt and its Wi-Fi prompt arrive together).
    func stillNeedsApproval(_ key: String) -> Bool {
        lock.lock()
        let ask: Bool
        if key.hasPrefix("usb:") {
            // USB: still attached, and not already streaming through adb (developer mode).
            let serial = String(key.dropFirst(4))
            let present = androidUsb.contains { $0.serial == serial }
            let adb = engines[TabletTarget.usb(serial: serial).key]
            ask = !stopping && present && !(adb?.state == .streaming || adb?.state == .connecting)
        } else {
            let claimed = Set(engines.values.compactMap(\.deviceId)).union(finishedIds)
            let tablet = wifiTablets.first { Self.approvalKey(for: $0) == key }
            ask = !stopping && tablet != nil && !(tablet?.deviceId.map(claimed.contains) ?? false)
        }
        if !ask { asked.remove(key) }   // gone or connected another way: ask again if it comes back alone
        lock.unlock()
        return ask && !isApproved(key)
    }

    private func androidUsbChanged(_ list: [AndroidUsbDevice]) {
        lock.lock()
        androidUsb = list
        let present = Set(list.map(\.registryID))
        switchAttempts = switchAttempts.filter { present.contains($0.key) }
        switchPending.formIntersection(present)
        lock.unlock()
        reconcile()
    }

    private static func usbLabel(_ d: AndroidUsbDevice) -> String {
        d.isAccessory ? "USB device \(d.serial)" : "\(d.label.isEmpty ? "Android device" : d.label) (\(d.serial))"
    }

    /// "host", "host:port" -> target (IPv6 addresses must be bracketed: "[fe80::1]:1450").
    static func addressTarget(_ s: String, defaultPort: Int) -> TabletTarget {
        var host = s.trimmingCharacters(in: .whitespaces)
        var port = defaultPort
        if host.hasPrefix("["), let close = host.firstIndex(of: "]") {
            let rest = host[host.index(after: close)...]
            if rest.hasPrefix(":"), let p = Int(rest.dropFirst()) { port = p }
            host = String(host[host.index(after: host.startIndex)..<close])
        } else if host.filter({ $0 == ":" }).count == 1, let i = host.lastIndex(of: ":"), let p = Int(host[host.index(after: i)...]) {
            port = p
            host = String(host[..<i])
        }
        return .address(host: host, port: UInt16(clamping: port))
    }

    private func startEngine(_ target: TabletTarget, port: Int) {
        let host = StreamHost(opts: opts, target: target, localPort: port)
        let key = target.key
        let entry = Entry(host: host, port: port)
        host.onState = { [weak self] s in self?.engineState(key, s) }
        host.onStats = { [weak self] snap in self?.engineStats(key, snap) }
        host.onProblem = { [weak self, weak host] msg in
            self?.onProblem?("\(host?.deviceName ?? key): \(msg)")
        }
        host.onIdentity = { [weak self] id, name in self?.engineIdentity(key, id, name) }
        lock.lock()
        guard !stopping, engines[key] == nil else { lock.unlock(); return }
        engines[key] = entry
        lock.unlock()
        let t = Thread { [weak self] in
            pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0)
            let code = host.run()
            self?.engineFinished(key, code: code)
        }
        t.name = "androidfinder.engine.\(key)"
        t.start()
        publishDevices()
    }

    private func engineFinished(_ key: String, code: Int32) {
        lock.lock()
        // CLI: a tablet is done once it had its session (or failed for good); an engine stopped before
        // reaching it (e.g. adb, when the tablet re-appears as a USB accessory) does not count.
        if !opts.service, engines[key]?.deviceId != nil || code != 0 {
            finished.insert(key)
            if let id = engines[key]?.deviceId { finishedIds.insert(id) }
        }
        engines[key] = nil
        exitCode = max(exitCode, code)
        lock.broadcast()
        lock.unlock()
        publishDevices()
        publishAggregate()
        reconcile()
    }

    private func engineState(_ key: String, _ s: HostState) {
        lock.lock()
        engines[key]?.state = s
        if !s.isActive || s == .waiting { engines[key]?.stats = nil }
        lock.unlock()
        publishDevices()
        publishAggregate()
        // A session ended (its tablet may have gone, or another link may now take it), or one started
        // (an engine waiting for the same tablet on another link can stop): look again.
        if s == .waiting || s == .streaming { reconcile() }
    }

    private func engineStats(_ key: String, _ snap: StatsSnapshot) {
        lock.lock(); engines[key]?.stats = snap; lock.unlock()
        publishDevices()
    }

    private func engineIdentity(_ key: String, _ id: String?, _ name: String) {
        lock.lock()
        engines[key]?.deviceId = id
        engines[key]?.name = name
        lock.unlock()
        publishDevices()
        reconcile()   // a Wi-Fi duplicate of this tablet can now be recognised
    }

    private func publishDevices() {
        lock.lock()
        let list = engines.map { key, e in
            DeviceStatus(key: key, name: e.name, transport: e.host.target.transportLabel, state: e.state, stats: e.stats)
        }.sorted { ($0.state == .streaming ? 0 : 1, $0.name) < ($1.state == .streaming ? 0 : 1, $1.name) }
        lock.unlock()
        onDevices?(list)
    }

    private func publishAggregate() {
        lock.lock()
        let states = engines.values.map(\.state)
        let stopping = self.stopping
        lock.unlock()
        if stopping { return }
        if states.contains(.streaming) { onState?(.streaming) }
        else if states.contains(.connecting) { onState?(.connecting) }
        else { onState?(.waiting) }
    }
}
