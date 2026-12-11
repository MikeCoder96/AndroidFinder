//
//  StreamHost.swift — the streaming engine for the AndroidFinder tablet app (`PROTOCOL.md`):
//  AV1 (SVT, software) or HEVC / H.264 (VideoToolbox, hardware), chosen by the tablet.
//
//  It is a service loop, not a one-shot session: it waits for the tablet app to become
//  reachable (USB via `adb forward`, or Wi-Fi), runs a session, and goes back to waiting when the
//  tablet goes away, until requestStop(). The virtual monitor lingers for a few seconds between
//  sessions so a quick reconnect does not reshuffle windows.
//
//  Per session:
//    tablet HELLO (resolution / refresh / quality chosen on the tablet)
//      -> CGVirtualDisplay at that geometry and refresh
//      -> ScreenCaptureKit, NV12 + BT.709, cursor NOT composited
//      -> AV1Encoder (SVT-AV1, low delay) or VTEncoder (HEVC / H.264), per the tablet's codec
//      -> VIDEO with at most `window` frames awaiting FRAME_DONE; newest capture wins meanwhile
//    cursor: sampled at ~125 Hz and sent as CURSOR_POS / CURSOR_SHAPE, drawn by the tablet as an
//            overlay (no encode cost, no video latency)
//    input:  MOUSE / SCROLL / PEN injected through InputInjector
//

import Foundation
import AppKit
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import Network

// MARK: - wire

enum WireMsg: UInt8 {
    case hello = 0x01, config = 0x02, frameDone = 0x03, keyframeRequest = 0x04
    case mouse = 0x20, scroll = 0x21, pen = 0x22
    case streamStart = 0x81, video = 0x82, cursorPos = 0x83, cursorShape = 0x84, notice = 0x85, hostStats = 0x86
    case audioStart = 0x87, audio = 0x88, audioStop = 0x89
    case ping = 0x7F, bye = 0x7E
}

private let maxPayload = 32 * 1024 * 1024

private extension Data {
    mutating func le<T: FixedWidthInteger>(_ v: T) {
        Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) }
    }
    func le<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        var v: T = 0
        Swift.withUnsafeMutableBytes(of: &v) { dst in
            copyBytes(to: dst, from: (startIndex + offset)..<(startIndex + offset + MemoryLayout<T>.size))
        }
        return T(littleEndian: v)
    }
}

/// What the tablet asks for (HELLO / CONFIG).
struct TabletConfig: Equatable {
    var device = "tablet"
    var width = 1920
    var height = 1200
    var fps = 60
    var quality = "high"
    var decoder = ""
    var hardwareDecoder = false
    /// Stream synthetic full motion so the tablet can measure what it sustains (PROTOCOL.md).
    var benchmark = false
    /// "av1" (SVT, software) | "hevc" | "h264" (VideoToolbox, hardware).
    var codec = "av1"
    /// The tablet plays the Mac's sound (PROTOCOL.md, Sound). Not part of the video configuration.
    var audio = false

    /// Everything but `audio`: a change here needs a new STREAM_START.
    var video: TabletConfig { var c = self; c.audio = false; return c }

    mutating func merge(json: [String: Any]) {
        if let v = json["device"] as? String { device = v }
        if let v = json["width"] as? Int { width = v }
        if let v = json["height"] as? Int { height = v }
        if let v = json["fps"] as? Int { fps = v }
        if let v = json["quality"] as? String { quality = v }
        if let v = json["decoder"] as? String { decoder = v }
        if let v = json["hardwareDecoder"] as? Bool { hardwareDecoder = v }
        if let v = json["benchmark"] as? Bool { benchmark = v }
        if let v = json["codec"] as? String { codec = v }
        if let v = json["audio"] as? Bool { audio = v }
    }

    /// Clamp to what the Mac can create and encode: even, 640x400…3840x2400, 24…120 fps.
    func sanitised() -> TabletConfig {
        var c = self
        c.width = min(3840, max(640, c.width)) & ~1
        c.height = min(2400, max(400, c.height)) & ~1
        c.fps = min(120, max(24, c.fps))
        if !["balanced", "high", "max"].contains(c.quality) { c.quality = "high" }
        if !["av1", "hevc", "h264"].contains(c.codec) { c.codec = "av1" }
        // VideoToolbox's H.264 tops out at level 5.2 (2,073,600 macroblocks/s): 2960x1848 fits at
        // 60 fps but not 120, so H.264 above that rate runs at 60.
        if c.codec == "h264" && ((c.width + 15) / 16) * ((c.height + 15) / 16) * c.fps > 2_073_600 {
            c.fps = 60
        }
        return c
    }

    /// The encoder for this configuration. AV1 = SVT on the CPU; HEVC/H.264 = the Mac's hardware
    /// encoder in constant-quality mode (measured in docs/streaming-notes.md, "Codecs").
    func makeEncoder(presetOverride: Int?, crfOverride: Int?) throws -> StreamEncoder {
        switch codec {
        case "hevc", "h264":
            return try VTEncoder(codec: codec == "hevc" ? .hevc : .h264, width: width, height: height,
                                 fps: fps, quality: hardwareQuality)
        default:
            return try AV1Encoder(encoderSettings(presetOverride: presetOverride, crfOverride: crfOverride))
        }
    }

    /// VideoToolbox quality per tier, by luma PSNR on 2960x1848 desktop content (window drag /
    /// full-screen zoom) so each tier matches or beats AV1's: 0.75 = 50.2 / 50.6 dB (AV1 balanced
    /// 49.7 / 47.7), 0.85 = 54.8 / 54.9 dB, still keyframe 55.8 (AV1 high 52.6 / 50.5, keyframe
    /// 58.6), 0.9 = 57.8 / 58.1 dB. Worst case (every frame a full-screen zoom of a busy desktop):
    /// 0.85 = 109, 0.9 = 170, 0.95 = 258 Mbit/s against the tablet HEVC decoder's nominal 160, so
    /// "max" stops at 0.9. H.264 reaches the same PSNR at the same values with ~25% more bits.
    var hardwareQuality: Double {
        ["balanced": 0.75, "max": 0.9][quality] ?? 0.85
    }

    /// Encoder settings, from the measurements in docs/streaming-notes.md: presets >= 11 cost more
    /// bits AND time on desktop content, so the fast tier is preset 10, not 12/13.
    /// CRFs are for the flat (hierarchical-levels=0) structure, chosen by measured luma PSNR on
    /// desktop content so each tier's worst frame is at least as good as before: balanced 20
    /// (~44.7 dB), high 12 (~47.7 dB), max 6 (~51.3 dB).
    func encoderSettings(presetOverride: Int?, crfOverride: Int?) -> AV1EncoderSettings {
        let (crf, mbr): (Int, Int) = {
            switch quality {
            case "balanced": return (20, 12_000)
            case "max": return (6, 50_000)
            default: return (12, 25_000)
            }
        }()
        let pixelRate = width * height * fps
        let preset = pixelRate <= 1920 * 1200 * 60 ? 9 : 10
        return AV1EncoderSettings(width: width, height: height, fps: fps,
                                  preset: presetOverride ?? preset, crf: crfOverride ?? crf,
                                  maxBitrateKbps: mbr)
    }
}

/// One tablet the Mac can reach.
enum TabletTarget: Hashable {
    /// Over USB in accessory mode (no developer mode), by USB serial number.
    case accessory(serial: String)
    /// Over USB through adb (`adb -s <serial> forward`).
    case usb(serial: String)
    /// A fixed network address (typed by the user or given on the command line).
    case address(host: String, port: UInt16)
    /// Found on Wi-Fi by Bonjour (`_androidfinder._tcp`), resolved on every connection attempt.
    case bonjour(name: String)

    var key: String {
        switch self {
        case .accessory(let s): return "aoa:\(s)"
        case .usb(let s): return "usb:\(s)"
        case .address(let h, let p): return "ip:\(h):\(p)"
        case .bonjour(let n): return "bonjour:\(n)"
        }
    }

    var transportLabel: String {
        switch self {
        case .accessory: return "USB"
        case .usb: return "USB (adb)"
        default: return "Wi-Fi"
        }
    }

    /// Until the tablet introduces itself.
    var placeholderName: String {
        switch self {
        case .accessory(let s), .usb(let s): return "USB \(s)"
        case .address(let h, let p): return p == 1450 ? h : "\(h):\(p)"
        case .bonjour(let n): return n
        }
    }
}

struct HostOptions {
    /// Find tablets over USB (accessory mode, and adb when USB debugging is on) and on Wi-Fi (Bonjour).
    var useUSB = true
    var useWiFi = true
    /// USB without developer mode: switch Android devices into accessory mode (AOA).
    var useAccessory = true
    /// Tablets at fixed addresses ("host" or "host:port"); connected without asking.
    var addresses: [String] = []
    var tabletPort = 1450
    /// Local port of the first USB device's adb forward; further devices count up from here.
    var usbBasePort = 1456
    var inject = true
    /// Keep waiting/reconnecting until stopped (GUI service). false = one session per tablet, then return.
    var service = true
    /// Frames sent but not yet FRAME_DONE'd. 2 keeps at most ~2 frames of queueing latency.
    var window = 2
    var presetOverride: Int?
    var crfOverride: Int?
    /// CLI diagnostics: force "av1" | "hevc" | "h264" regardless of what the tablet asks for.
    var codecOverride: String?
    /// CLI diagnostics: stream synthetic full motion at the tablet's fps (PROTOCOL.md `benchmark`),
    /// so codecs can be compared on an identical, constant workload.
    var benchmark = false
    /// CLI diagnostics: stop after this many seconds of streaming (0 = never).
    var seconds = 0.0
    /// Ask for Screen Recording / Accessibility when missing (user-initiated sessions only).
    var requestPermissions = true
    /// On battery: run the hardware encoder in its power-saving real-time mode (+10–20 ms per
    /// frame) and suggest a hardware codec to tablets streaming AV1.
    var batterySaver = true
    /// Tests: behave as if the Mac were on battery.
    var assumeBattery = false

    /// Battery saving applies right now.
    var savingBattery: Bool { batterySaver && (assumeBattery || SystemMonitor.shared.onBattery) }
}

// MARK: - engine

final class StreamHost: @unchecked Sendable {
    var onState: ((HostState) -> Void)?
    var onStats: ((StatsSnapshot) -> Void)?
    var onProblem: ((String) -> Void)?
    /// After HELLO: the tablet's deviceId (nil for apps that do not send one) and its name.
    var onIdentity: ((String?, String) -> Void)?

    let target: TabletTarget
    private let opts: HostOptions
    private let localPort: Int
    private let stopLock = NSCondition()
    private var stopRequested = false
    private var activeSocket: TabletLink?

    private var display: VirtualDisplay?
    private var displayConfig: (w: Int, h: Int, refresh: Double)?
    private var displayIdleSince: Date?
    private var forwardReady = false
    /// Names the virtual display and keys its serial number, so macOS keeps each tablet's place in
    /// the display arrangement across reconnects.
    private var identityLock = NSLock()
    private var _deviceName: String
    private var displayKey: String

    /// `localPort`: this tablet's adb forward port (USB targets only).
    init(opts: HostOptions, target: TabletTarget, localPort: Int = 0) {
        self.opts = opts
        self.target = target
        self.localPort = localPort
        _deviceName = target.placeholderName
        displayKey = target.key
    }

    var deviceName: String { identityLock.lock(); defer { identityLock.unlock() }; return _deviceName }
    /// Stable per tablet ("device:<deviceId>", else the connection target): keys its display and speaker.
    var identityKey: String { identityLock.lock(); defer { identityLock.unlock() }; return displayKey }

    /// Engine log lines carry the tablet's name.
    fileprivate func log(_ s: String) { logTagged(deviceName, s) }

    func requestStop() {
        stopLock.lock()
        stopRequested = true
        let s = activeSocket
        stopLock.broadcast()
        stopLock.unlock()
        s?.shutdown()
    }

    private var stopped: Bool {
        stopLock.lock(); defer { stopLock.unlock() }
        return stopRequested
    }

    /// Sleep that returns early on requestStop().
    private func pause(_ seconds: Double) {
        stopLock.lock()
        if !stopRequested { _ = stopLock.wait(until: Date().addingTimeInterval(seconds)) }
        stopLock.unlock()
    }

    /// Run until stopped (service) or after one session (CLI). Returns a process exit code.
    @discardableResult
    func run() -> Int32 {
        log("engine started (\(target.transportLabel))")
        var waitingLogged = false
        var exitCode: Int32 = 0
        onState?(.waiting)
        var waitingSince = Date()
        while !stopped {
            releaseLingeringDisplay(force: false)
            // Retry quickly for a minute, then every 5 s: an idle Mac should not keep knocking.
            let retry = Date().timeIntervalSince(waitingSince) < 60 ? 1.5 : 5.0
            guard let sock = connectToTablet(quiet: waitingLogged) else {
                if !waitingLogged {
                    log("waiting for the AndroidFinder app on the tablet (open it; the Mac connects automatically)")
                    waitingLogged = true
                }
                pause(retry)
                continue
            }
            let outcome = runSession(sock)
            stopLock.lock(); activeSocket = nil; stopLock.unlock()
            sock.close()
            switch outcome {
            case .notListening:
                // adb accepts locally even when nothing listens on the tablet: an ordinary "app not
                // open yet", so stay in the waiting state and retry quietly.
                if !waitingLogged {
                    log("waiting for the AndroidFinder app on the tablet (open it; the Mac connects automatically)")
                    waitingLogged = true
                }
                pause(retry)
                continue
            case .ended(let reason):
                log("session ended: \(reason)")
            case .fatal(let reason, let code):
                log("session failed: \(reason)")
                onProblem?(reason)
                exitCode = code
                if opts.service { pause(5) }
            }
            waitingLogged = false
            waitingSince = Date()
            displayIdleSince = Date()
            if !opts.service { break }
            if !stopped { onState?(.waiting) }
        }
        releaseLingeringDisplay(force: true)
        removeForward()
        onState?(exitCode == 0 ? .idle : .error)
        log("engine stopped")
        return exitCode
    }

    // MARK: transport

    /// One connection attempt. Returns a socket whose first message is a valid HELLO-in-waiting,
    /// i.e. the tablet app actually answered (adb accepts the local connection even when nothing
    /// listens on the tablet, so a bare connect proves nothing).
    private func connectToTablet(quiet: Bool) -> TabletLink? {
        let link: TabletLink
        if case .accessory(let serial) = target {
            guard let l = try? AccessoryLink(serial: serial) else { return nil }
            // Wake the tablet straight away (its 5 s watchdog, and a read left from an old session);
            // it answers with HELLO once its app has the accessory open.
            l.setTimeouts(2)
            guard (try? l.writeAll(Data([WireMsg.ping.rawValue, 0, 0, 0, 0]))) != nil else { l.close(); return nil }
            link = l
        } else {
            let endpoint: (String, UInt16)
            switch target {
            case .usb(let serial):
                guard ensureForward(serial) else { return nil }
                endpoint = ("127.0.0.1", UInt16(localPort))
            case .address(let host, let port):
                endpoint = (host, port)
            case .bonjour(let name):
                guard let ep = TabletDiscovery.shared.resolve(name: name) else { return nil }
                endpoint = ep
            case .accessory:
                return nil
            }
            guard let s = try? TCPSocket(host: endpoint.0, port: endpoint.1, connectTimeout: 2) else {
                forwardReady = false   // USB: the forward vanished (unplugged, adb restarted)
                return nil
            }
            link = s
        }
        stopLock.lock(); activeSocket = link; stopLock.unlock()
        if stopped { link.close(); return nil }
        return link
    }

    /// One adb forward per USB tablet, made once and kept while the tablet stays attached.
    private func ensureForward(_ serial: String) -> Bool {
        if forwardReady { return true }
        _ = USBForward.adb(["-s", serial, "forward", "--remove", "tcp:\(localPort)"])
        guard let r = USBForward.adb(["-s", serial, "forward", "tcp:\(localPort)", "tcp:\(opts.tabletPort)"]),
              r.status == 0 else {
            log("adb forward failed")
            return false
        }
        forwardReady = true
        log("adb forward tcp:\(localPort) -> tcp:\(opts.tabletPort)")
        return true
    }

    private func removeForward() {
        guard case .usb(let serial) = target, forwardReady else { return }
        _ = USBForward.adb(["-s", serial, "forward", "--remove", "tcp:\(localPort)"])
        forwardReady = false
    }

    // MARK: virtual display

    private func acquireDisplay(width: Int, height: Int, fps: Int) -> VirtualDisplay? {
        // The monitor refresh is independent of the encoded rate; macOS rejects odd low refreshes.
        let refresh: Double = fps > 60 ? 120 : 60
        if let d = display, let c = displayConfig, c.w == width, c.h == height, c.refresh == refresh,
           onlineDisplayIDs().contains(d.displayID) {
            displayIdleSince = nil
            d.apply(TextSize.current)
            return d
        }
        releaseLingeringDisplay(force: true)
        for attempt in 1...3 {
            // The first try uses this tablet's own serial (macOS remembers where it was placed);
            // a retry takes a random one in case a stale display still holds it.
            let serial = attempt == 1 ? Self.displaySerial(for: displayKey) : UInt32.random(in: 1...UInt32.max) | 1
            if let d = VirtualDisplay(width: width, height: height, refresh: refresh, name: deviceName,
                                      serialNumber: serial), d.displayID != 0 {
                display = d
                displayConfig = (width, height, refresh)
                displayIdleSince = nil
                log("virtual display \(d.displayID): \(width)x\(height) @ \(Int(refresh)) Hz, bounds \(d.bounds)")
                return d
            }
            log("virtual display creation failed (attempt \(attempt)/3)")
            Thread.sleep(forTimeInterval: 0.7)
        }
        return nil
    }

    /// Keep the monitor for 10 s after a session so a reconnect does not move windows around.
    private func releaseLingeringDisplay(force: Bool) {
        guard let d = display else { return }
        if !force, let since = displayIdleSince, Date().timeIntervalSince(since) < 10 { return }
        if !force && displayIdleSince == nil { return }
        d.destroy()
        display = nil
        displayConfig = nil
        displayIdleSince = nil
    }

    /// FNV-1a of the tablet's identity: stable across launches, never 0.
    private static func displaySerial(for key: String) -> UInt32 {
        var h: UInt32 = 2166136261
        for b in key.utf8 { h = (h ^ UInt32(b)) &* 16777619 }
        return h | 1
    }

    // MARK: permissions

    /// The system prompts are shown once per process, whichever tablet connects first.
    private static let permissionLock = NSLock()
    private static var permissionsRequested = false

    private func checkPermissions() -> (capture: Bool, inject: Bool) {
        var capture = CGPreflightScreenCaptureAccess()
        var inject = AXIsProcessTrusted() || CGPreflightPostEventAccess()
        Self.permissionLock.lock()
        let ask = opts.requestPermissions && !Self.permissionsRequested && (!capture || (opts.inject && !inject))
        if ask { Self.permissionsRequested = true }
        Self.permissionLock.unlock()
        if ask {
            onMainSync {
                if !capture { capture = CGRequestScreenCaptureAccess() }
                if self.opts.inject && !inject {
                    let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                    inject = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
                }
            }
        }
        return (capture, inject)
    }

    private func onMainSync(_ body: @escaping () -> Void) {
        if Thread.isMainThread { body() } else { DispatchQueue.main.sync(execute: body) }
    }

    // MARK: session

    fileprivate enum Outcome {
        case notListening
        case ended(String)
        case fatal(String, Int32)
    }

    private func runSession(_ sock: TabletLink) -> Outcome {
        sock.setTimeouts(5)

        // HELLO opens every session. A USB accessory pipe can still hold the end of the previous
        // session (the tablet's PINGs and FRAME_DONEs until its watchdog noticed): skip those. The
        // tablet starts a session on the first bytes it receives, so on an accessory keep pinging
        // once a second until HELLO (a 1 s read timeout there consumes nothing: whole transfers only).
        let accessory = sock is AccessoryLink
        if accessory { sock.setTimeouts(1) }
        var first: (WireMsg?, Data) = (nil, Data())
        let deadline = Date().addingTimeInterval(5)
        repeat {
            do {
                first = try Self.readMessage(sock)
            } catch SocketError.io(let e) where accessory && e == EAGAIN && Date() < deadline {
                guard (try? sock.writeAll(Data([WireMsg.ping.rawValue, 0, 0, 0, 0]))) != nil else { return .notListening }
                continue
            } catch {
                return .notListening
            }
        } while first.0 != .hello && Date() < deadline
        sock.setTimeouts(5)
        guard first.0 == .hello, let json = Self.json(first.1) else {
            return .notListening
        }
        onState?(.connecting)
        var requested = TabletConfig()
        requested.merge(json: json)
        if let forced = opts.codecOverride { requested.codec = forced }
        if opts.benchmark { requested.benchmark = true }
        adoptIdentity(json)
        log("<- HELLO \(String(data: first.1, encoding: .utf8) ?? "")")

        let session = StreamSession(host: self, sock: sock, opts: opts)
        let perms = checkPermissions()
        guard perms.capture else {
            session.sendNotice("error", "Screen Recording is not allowed for AndroidFinder on the Mac. "
                + "Enable it in System Settings → Privacy & Security → Screen & System Audio Recording, then reconnect.")
            return .fatal("Screen Recording permission is missing: System Settings → Privacy & Security → "
                          + "Screen & System Audio Recording → enable AndroidFinder, then reconnect.", 3)
        }
        if opts.inject && !perms.inject {
            session.sendNotice("warning", "Accessibility is not allowed for AndroidFinder on the Mac, so touch and pen input are disabled.")
            onProblem?("Accessibility permission is missing, so touch input is disabled: System Settings → "
                       + "Privacy & Security → Accessibility → enable AndroidFinder.")
        }
        return session.run(initial: requested.sanitised(), injectAllowed: opts.inject && perms.inject)
    }

    fileprivate func displayFor(_ c: TabletConfig) -> VirtualDisplay? {
        acquireDisplay(width: c.width, height: c.height, fps: c.fps)
    }

    /// HELLO's deviceId / deviceName (PROTOCOL.md): the log tag, the display's name and serial.
    private func adoptIdentity(_ json: [String: Any]) {
        let rawId = (json["deviceId"] as? String)?.lowercased()
        let id = rawId.flatMap { $0.count == 16 && $0.allSatisfy(\.isHexDigit) ? $0 : nil }
        let name = [json["deviceName"] as? String, json["device"] as? String]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? target.placeholderName
        identityLock.lock()
        _deviceName = String(name.prefix(48))
        if let id { displayKey = "device:\(id)" }
        identityLock.unlock()
        onIdentity?(id, deviceName)
    }

    /// The monitor disappeared underneath us (macOS can tear a virtual display down, e.g. around
    /// sleep or display reconfiguration). Drop it so the next session creates a fresh one instead of
    /// reusing a dead display forever.
    fileprivate func invalidateDisplay() {
        guard let d = display else { return }
        log("virtual display \(d.displayID) is gone; it will be re-created on the next connection")
        d.destroy()
        display = nil
        displayConfig = nil
        displayIdleSince = nil
    }

    fileprivate func publish(state: HostState) { onState?(state) }
    fileprivate func publish(stats: StatsSnapshot) { onStats?(stats) }
    fileprivate var isStopping: Bool { stopped }

    // MARK: framing helpers

    static func readMessage(_ sock: TabletLink) throws -> (WireMsg?, Data) {
        let head = try sock.readExactly(5)
        let type = head[head.startIndex]
        let len = Int(head.le(UInt32.self, at: 1))
        guard len <= maxPayload else { throw SocketError.io(EPROTO) }
        let payload = len > 0 ? try sock.readExactly(len) : Data()
        return (WireMsg(rawValue: type), payload)
    }

    static func json(_ d: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }
}

// MARK: - one connected session

private final class StreamSession: @unchecked Sendable {
    private unowned let host: StreamHost
    private let sock: TabletLink
    private let opts: HostOptions
    private let writeLock = NSLock()
    private var lastWrite = Date()

    /// Guards everything below; `cond` wakes the encode loop.
    private let cond = NSCondition()
    private var failure: String?
    private var pendingConfig: TabletConfig?
    /// The tablet sent HELLO again (it restarted its session on the same link): it needs a new
    /// STREAM_START and a keyframe even if nothing changed.
    private var pendingHello = false
    /// The display's mode changed (text size): capture again at its new size.
    private var pendingModeChange = false
    private var keyframeRequested = true
    private var latest: CVPixelBuffer?       // newest capture not yet encoded
    private var last: CVPixelBuffer?         // last encoded picture (re-encoded for keyframe requests)
    private var outstanding: [UInt32: UInt64] = [:]   // seq -> send time (ns)
    private var sequence: UInt32 = 0
    private var captureGeneration = 0
    /// Pictures submitted to the encoder and not yet out of it (VideoToolbox overlaps frames; SVT
    /// is synchronous, so 0 whenever the loop looks). Counted in the window with `outstanding`.
    private var encoding = 0
    /// When the encoder last made progress while frames were inside it (stall watchdog).
    private var encodingSince: UInt64 = 0
    /// Bumped whenever the encoder is replaced; output of an older generation is dropped.
    private var encoderGeneration = 0
    /// Held from the generation check through the VIDEO write, and while bumping the generation, so no
    /// frame of a retired encoder can reach the wire after the next STREAM_START.
    private let videoLock = NSLock()

    // stats (guarded by cond)
    private var stCaptured = 0, stDropped = 0, stDroppedTotal = 0, stSent = 0, stSentTotal = 0
    private var stAcks = 0, stBytes = 0
    private var stRtt: [Double] = [], stEncode: [Double] = [], stDecode: [Double] = []
    /// Reader thread: input messages and the slowest message handling (input injection) per second.
    private var stInput = 0, stHandleMaxMs = 0.0
    /// Largest interval between consecutive input messages (under 1 s: within one gesture).
    private var stInputGapMaxMs = 0.0, lastInputNs: UInt64 = 0
    /// Largest interval between consecutive captured / sent frames in the second (stutter, which
    /// per-second rates hide). lastCapturedNs / lastSentNs: guarded by cond.
    private var stCaptureGapMaxMs = 0.0, stSendGapMaxMs = 0.0
    /// Capture gaps of 25 ms–1 s in the second: 3+ missed refreshes in the middle of motion (a visible
    /// hitch); longer gaps are just a still screen.
    private var stCaptureStutters = 0
    private var lastCapturedNs: UInt64 = 0, lastSentNs: UInt64 = 0

    private var config = TabletConfig()
    private var display: VirtualDisplay?
    private var stream: SCStream?
    private var sink: CaptureOutput?
    private var encoder: StreamEncoder?
    private let injector: InputInjector
    private var sessionStart = Date()

    init(host: StreamHost, sock: TabletLink, opts: HostOptions) {
        self.host = host
        self.sock = sock
        self.opts = opts
        injector = InputInjector(enabled: opts.inject)
    }

    private func log(_ s: String) { host.log(s) }

    // MARK: outgoing

    private func send(_ type: WireMsg, _ payload: Data) throws {
        var msg = Data(capacity: payload.count + 5)
        msg.append(type.rawValue)
        msg.le(UInt32(payload.count))
        msg.append(payload)
        writeLock.lock()
        defer { writeLock.unlock() }
        try sock.writeAll(msg)
        lastWrite = Date()
    }

    func sendNotice(_ level: String, _ text: String) {
        if let d = try? JSONSerialization.data(withJSONObject: ["level": level, "text": text]) {
            try? send(.notice, d)
        }
    }

    // MARK: sound (PROTOCOL.md, Sound)

    /// Session thread: this tablet as a sound output of the Mac, while it wants sound.
    private var speaker: TabletSpeaker?
    /// Sends AUDIO in order without holding up the capture (a keyframe write can take ~40 ms on USB).
    private let audioQueue = DispatchQueue(label: "androidfinder.audio.send", qos: .userInteractive)
    // audioQueue only.
    private var audioActive = false
    private var sentAudioFormat: TabletSpeaker.Format?
    /// Chunks handed to audioQueue and not yet sent (capture queue increments, audioQueue decrements).
    private let audioBacklogLock = NSLock()
    private var audioBacklog = 0

    /// Session thread: publish / remove this tablet as a sound output (System Settings → Sound).
    private func setAudio(_ on: Bool, notify: Bool = true) {
        if on, speaker == nil {
            audioQueue.async { [self] in audioActive = true }
            let key = host.identityKey.replacingOccurrences(of: ":", with: "-")
            do {
                speaker = try TabletSpeaker(name: host.deviceName, id: key) { [weak self] f, pcm in self?.queueAudio(f, pcm) }
            } catch {
                audioQueue.async { [self] in audioActive = false }
                log("sound: \(error)")
                sendNotice("warning", "This tablet could not be added as a sound output of the Mac (\(error)). "
                    + "Allow AndroidFinder in System Settings → Privacy & Security → Screen & System Audio "
                    + "Recording → System Audio Recording Only, then turn Play sound off and on.")
            }
        } else if !on, let s = speaker {
            s.close()
            speaker = nil
            audioQueue.async { [self] in
                audioActive = false
                sentAudioFormat = nil
                if notify { try? send(.audioStop, Data()) }
            }
            log("sound: \"\(host.deviceName)\" removed from the Mac's sound outputs")
        }
    }

    /// Capture queue: hand ~10 ms to this session's sender; drop it when the link is ~150 ms behind.
    private func queueAudio(_ f: TabletSpeaker.Format, _ pcm: Data) {
        audioBacklogLock.lock()
        let behind = audioBacklog >= 15
        if !behind { audioBacklog += 1 }
        audioBacklogLock.unlock()
        if behind { return }
        audioQueue.async { [self] in
            defer { audioBacklogLock.lock(); audioBacklog -= 1; audioBacklogLock.unlock() }
            guard audioActive else { return }
            if sentAudioFormat != f {
                let start: [String: Any] = ["rate": f.rate, "channels": f.channels, "format": "s16le"]
                guard let d = try? JSONSerialization.data(withJSONObject: start), (try? send(.audioStart, d)) != nil else { return }
                sentAudioFormat = f
            }
            try? send(.audio, pcm)   // a failing link ends the session through the reader / video path
        }
    }

    private func fail(_ reason: String) {
        cond.lock()
        if failure == nil { failure = reason }
        cond.broadcast()
        cond.unlock()
    }

    // MARK: run

    func run(initial: TabletConfig, injectAllowed: Bool) -> StreamHost.Outcome {
        injector.enabled = injectAllowed
        // Every engine thread is on the display's critical path: the reader delivers FRAME_DONE (which
        // gates the next frame) and the tablet's touches; at default QoS it was starved during live
        // drags and the round trip rose from ~15 to 60-100 ms.
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
        Thread.detachNewThread { [self] in
            pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
            readerLoop()
        }
        // A menu-bar app with no visible window is an App Nap candidate; a live display must not be
        // throttled or have its timers coalesced.
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical], reason: "Streaming the extended display to the tablet")
        defer { ProcessInfo.processInfo.endActivity(activity) }

        do {
            try start(initial)
        } catch {
            fail("could not start the stream: \(error)")
        }
        if initial.audio { setAudio(true) }
        startCursor()
        host.publish(state: .streaming)
        sessionStart = Date()
        let deadline = opts.seconds > 0 ? Date().addingTimeInterval(opts.seconds) : Date.distantFuture
        var statsAt = Date()

        while true {
            cond.lock()
            while failure == nil && pendingConfig == nil && !pendingModeChange && !host.isStopping
                    && !(outstanding.count + encoding < window && (latest != nil || (keyframeRequested && last != nil)))
                    && Date().timeIntervalSince(statsAt) < 1.0 && Date() < deadline {
                _ = cond.wait(until: min(statsAt.addingTimeInterval(1.0), deadline))
            }
            if let f = failure { cond.unlock(); finish(); return .ended(f) }
            if host.isStopping { cond.unlock(); finish(); return .ended("stopped on the Mac") }
            if Date() >= deadline { cond.unlock(); finish(); return .ended("--seconds elapsed") }
            let newConfig = pendingConfig
            let fresh = pendingHello
            pendingConfig = nil
            pendingHello = false
            let modeChanged = pendingModeChange
            pendingModeChange = false
            var picture: CVPixelBuffer?
            var key = false
            if outstanding.count + encoding < window {
                if let p = latest {
                    picture = p; latest = nil
                } else if keyframeRequested, let p = last {
                    picture = p
                }
                if picture != nil { key = keyframeRequested; keyframeRequested = false }
            }
            cond.unlock()

            if let c = newConfig {
                do { try restart(c, force: fresh) } catch { fail("reconfigure failed: \(error)") }
                continue
            }
            if modeChanged { followDisplayMode() }
            if let p = picture { encodeAndSend(p, keyframe: key) }
            if Date().timeIntervalSince(statsAt) >= 1.0 {
                publishStats(interval: Date().timeIntervalSince(statsAt))
                statsAt = Date()
                cond.lock()
                let stalled = encoding > 0 && DispatchTime.now().uptimeNanoseconds - encodingSince > 2_000_000_000
                cond.unlock()
                if stalled { fail("the video encoder stopped returning frames") }
                secondTick()
            }
        }
    }

    /// Hands the picture to the encoder; `frameEncoded` sends it. SVT calls back before submit
    /// returns; VideoToolbox calls back on its own thread while the loop already feeds the next frame.
    private func encodeAndSend(_ picture: CVPixelBuffer, keyframe: Bool) {
        guard let enc = encoder else { return }
        // Battery: the hardware encoder's real-time mode clocks the media engine down to just keep up.
        // Also when the default mode measured too slow for the frame rate (`realTimeForCapacity`).
        if let vt = enc as? VTEncoder { vt.realTime = opts.savingBattery || realTimeForCapacity }
        let t0 = DispatchTime.now().uptimeNanoseconds
        cond.lock()
        if encoding == 0 { encodingSince = t0 }
        encoding += 1
        let generation = encoderGeneration
        cond.unlock()
        // `enc` weakly: a pending frame must not keep a retired encoder alive (see retireEncoder).
        enc.submit(nv12: picture, keyframe: keyframe) { [self, weak enc] result in
            frameEncoded(result, picture: picture, keyframe: keyframe, generation: generation,
                         submittedAt: t0, encoder: enc)
        }
    }

    /// Called once per submitted picture, in submission order.
    private func frameEncoded(_ result: Result<(data: Data, isKey: Bool), Error>, picture: CVPixelBuffer,
                              keyframe: Bool, generation: Int, submittedAt t0: UInt64, encoder enc: StreamEncoder?) {
        videoLock.lock()
        defer { videoLock.unlock() }
        let t1 = DispatchTime.now().uptimeNanoseconds
        cond.lock()
        guard generation == encoderGeneration else { cond.unlock(); return }   // retired encoder
        encoding -= 1
        encodingSince = t1
        let out: (data: Data, isKey: Bool)
        switch result {
        case .success(let o):
            out = o
        case .failure(VTEncoderError.noOutput):
            // The encoder skipped this picture (nothing references it): free the slot, carry on;
            // a skipped keyframe is asked for again.
            stDropped += 1; stDroppedTotal += 1
            if keyframe { keyframeRequested = true }
            cond.broadcast()
            cond.unlock()
            return
        case .failure(let error):
            cond.unlock()
            fail("encoder: \(error)")
            return
        }
        let seq = sequence
        sequence &+= 1
        outstanding[seq] = t1
        last = picture
        stEncode.append(Double(t1 - t0) / 1e6)
        cond.unlock()

        var payload = Data(capacity: out.data.count + 13)
        payload.le(seq)
        payload.le(UInt64((t1 &- sessionNanos) / 1000))
        payload.append(out.isKey ? 1 : 0)
        payload.append(out.data)
        let t2 = DispatchTime.now().uptimeNanoseconds
        do { try send(.video, payload) } catch {
            fail("send failed: \(error)")
            return
        }
        let t3 = DispatchTime.now().uptimeNanoseconds
        // Anything over ~6 frames at 60 Hz is a visible freeze: say exactly where the time went.
        let totalMs = Double(t3 - t0) / 1e6
        if totalMs > 100 {
            log(String(format: "[stream] slow frame #%u: %.0f ms total = %@ + wire %.1f ms (%d KB%@)",
                       seq, totalMs, enc?.stageSummary ?? "encode", Double(t3 - t2) / 1e6,
                       out.data.count / 1024, out.isKey ? ", key" : ""))
        }
        cond.lock()
        stSent += 1; stSentTotal += 1; stBytes += payload.count + 5
        if lastSentNs != 0 { stSendGapMaxMs = max(stSendGapMaxMs, Double(t3 &- lastSentNs) / 1e6) }
        lastSentNs = t3
        cond.unlock()
    }

    private let sessionNanos: UInt64 = DispatchTime.now().uptimeNanoseconds

    /// Frames allowed without FRAME_DONE. A frame slot is busy for encode + round trip, so the window
    /// caps the rate at window / (encode + rtt). With 2 slots, 120 Hz at 1920x1200 (~6 + 12 ms) topped
    /// out near 94 fps and 60 Hz at 2960x1848 (~13.5 + 18 ms) at a steady 50 fps; 3 slots lift both
    /// to the target. 2960x1848 at 120 Hz (~17 + 11.5 ms) needs 4: with 3 it sent ~98 of ~109
    /// captured frames (uneven pacing, visible as judder while dragging), with 4 ~108 at the same
    /// round trip. Sized each second from the measurements (`neededWindow`), 4 at most; an extra
    /// slot only adds latency if the tablet decodes slower than frames arrive.
    private var window: Int {
        let heavy = config.fps > 60 || config.width * config.height > 1920 * 1200
        return min(4, max(opts.window, heavy ? 3 : 0, neededWindow))
    }
    /// Slots that keep `fps` frames in flight over the last second's encode + round trip, +25 %.
    private var neededWindow = 0
    /// Session thread: the default encoder mode measured too slow for this stream (see publishStats).
    private var realTimeForCapacity = false

    // MARK: pipeline (display + capture + encoder)

    private func start(_ c: TabletConfig) throws {
        // Benchmark streams are synthetic (the main display scrolling), so they keep the current
        // monitor: re-creating a display makes macOS re-arrange screens and every app re-lay out,
        // which competes with the encoder for seconds and would distort the measurement.
        cond.lock()
        let current = display
        cond.unlock()
        guard let d = (c.benchmark ? current : nil) ?? host.displayFor(c) else {
            throw NSError(domain: "AV1", code: 5, userInfo: [NSLocalizedDescriptionKey:
                "could not create the virtual display (another virtual display session may still be running)"])
        }
        cond.lock()
        config = c
        display = d
        neededWindow = 0   // re-measured for the new size / rate
        realTimeForCapacity = false
        cursorReset = true
        cond.unlock()
        injector.displayID = d.displayID
        if !c.benchmark {
            d.onModeChange = { [weak self] in
                guard let self else { return }
                cond.lock(); pendingModeChange = true; cond.broadcast(); cond.unlock()
            }
        }
        let enc = try c.makeEncoder(presetOverride: opts.presetOverride, crfOverride: opts.crfOverride)
        encoder = enc
        if let av1 = enc as? AV1Encoder {
            let s = av1.settings
            log("encoder: SVT-AV1 preset \(s.preset) crf \(s.crf) cap \(s.maxBitrateKbps) kbit/s, "
                + "\(c.width)x\(c.height)@\(c.fps), tiles \(1 << s.tileColumnsLog2)x\(1 << s.tileRowsLog2), window \(window)")
        } else {
            log("encoder: \(enc.name) quality \(c.hardwareQuality) (no bitrate cap), \(c.width)x\(c.height)@\(c.fps), window \(window)")
        }
        // Reset BEFORE capture starts: the primed first picture and early ScreenCaptureKit frames
        // arrive during startCapture, and wiping them afterwards left a static desktop with nothing
        // to send (a black tablet until something changed). STREAM_START still precedes every VIDEO
        // frame because frames are only encoded on this thread, after start() returns.
        cond.lock()
        outstanding.removeAll()
        keyframeRequested = true
        latest = nil
        last = nil
        cond.unlock()
        try startCapture(d, c)

        let start: [String: Any] = ["proto": 2, "width": c.width, "height": c.height, "fps": c.fps,
                                    "codec": enc.codecTag, "encoder": enc.name,
                                    "host": Foundation.Host.current().localizedName ?? "Mac",
                                    "bitrateKbps": enc.bitrateKbps, "benchmark": c.benchmark]
        try send(.streamStart, try JSONSerialization.data(withJSONObject: start))
        log("-> STREAM_START \(c.width)x\(c.height)@\(c.fps) \(enc.codecTag) quality \(c.quality) (tablet \(c.device), decoder \(c.decoder)\(c.hardwareDecoder ? " hw" : " sw"))")
    }

    /// The display's mode changed under the stream (text size, from the app or System Settings): the
    /// display has a new size in points and pixels, so capture starts over at it. Touch maps through
    /// the live bounds and the cursor's position and size follow by themselves once resent.
    private func followDisplayMode() {
        cond.lock(); let d = display, c = config; cond.unlock()
        guard let d, !c.benchmark else { return }
        log("display mode changed: \(d.modeDescription), text size \(d.textSize?.title ?? "custom"); capturing again")
        stopCapture()
        do { try startCapture(d, c) } catch { fail("capture restart failed: \(error)"); return }
        cond.lock(); cursorReset = true; keyframeRequested = true; cond.unlock()
        refreshCursor()
        // Chosen in System Settings: remember it for the next connection and show it in Settings.
        if let size = d.textSize, size != TextSize.current {
            UserDefaults.standard.set(size.rawValue, forKey: TextSize.defaultsKey)
            DispatchQueue.main.async { NotificationCenter.default.post(name: TextSize.changed, object: nil) }
        }
    }

    private func restart(_ c: TabletConfig, force: Bool = false) throws {
        // Only `audio` changed: sound on / off, the video stream carries on untouched.
        if !force && c.video == config.video {
            if c.audio != config.audio {
                cond.lock(); config.audio = c.audio; cond.unlock()
                setAudio(c.audio)
            }
            return
        }
        log(force ? "<- HELLO again: the tablet restarted its session, starting over"
                  : "<- CONFIG \(c.width)x\(c.height)@\(c.fps) \(c.codec) \(c.quality): reconfiguring")
        stopCapture()
        retireEncoder()
        try start(c)
        // A restarted tablet session has a fresh player: announce the format again.
        if force { audioQueue.async { [self] in sentAudioFormat = nil } }
        setAudio(c.audio)
        refreshCursor()
    }

    private func startCapture(_ d: VirtualDisplay, _ c: TabletConfig) throws {
        // ScreenCaptureKit needs a moment to list a newly created display.
        var scDisplay: SCDisplay?
        var mainDisplay: SCDisplay?
        for _ in 0..<20 {
            let content = try awaitSCK { try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
            scDisplay = content.displays.first { $0.displayID == d.displayID }
            mainDisplay = content.displays.first { $0.displayID == CGMainDisplayID() }
            if scDisplay != nil { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard let scDisplay else {
            cond.lock(); displayLost = true; cond.unlock()
            throw NSError(domain: "AV1", code: 8, userInfo: [NSLocalizedDescriptionKey:
                "ScreenCaptureKit does not offer the virtual display"])
        }
        let cfg = SCStreamConfiguration()
        cfg.width = c.width
        cfg.height = c.height
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        cfg.colorSpaceName = CGColorSpace.sRGB
        cfg.showsCursor = false            // the tablet draws the cursor (CURSOR_SHAPE/POS)
        cfg.capturesAudio = false
        // Up to 3 surfaces are held by the engine (newest capture, the one being encoded, the last
        // encoded for keyframe requests); with the default pool ScreenCaptureKit skips frames.
        cfg.queueDepth = 8
        // Half the frame period: macOS composes the display at its refresh rate with some jitter, and
        // a 1/fps limit made ScreenCaptureKit discard every frame that came a little early (2960x1848
        // @120, regular motion: 103-113 captured, a repeated refresh every ~7 on the tablet; with
        // 1/(2*fps): up to 120 captured, 112 shown, almost no repeats). The display itself cannot
        // compose faster than its refresh, and the tablet paces whatever arrives to its own.
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(c.fps * 2))
        let filter = SCContentFilter(display: scDisplay, excludingWindows: [])

        // ScreenCaptureKit is change-driven and emits nothing for a static, freshly created
        // display, so the first picture (and the benchmark source) comes from a one-shot screenshot.
        // The benchmark scrolls the MAIN display's picture: real text and UI, which is what decode cost
        // depends on (the fresh virtual desktop is mostly wallpaper).
        let shotFilter = c.benchmark ? SCContentFilter(display: mainDisplay ?? scDisplay, excludingWindows: []) : filter
        let first = try? awaitSCK { try await SCScreenshotManager.captureSampleBuffer(contentFilter: shotFilter, configuration: cfg) }
        let firstPB = first.flatMap { CMSampleBufferGetImageBuffer($0) }

        if c.benchmark {
            guard let src = firstPB else {
                throw NSError(domain: "AV1", code: 10, userInfo: [NSLocalizedDescriptionKey: "benchmark: no source picture"])
            }
            synthetic = SyntheticSource(source: src, width: c.width, height: c.height, fps: c.fps) { [weak self] pb in
                self?.captured(pb)
            }
            log("benchmark source: desktop picture scrolling at \(c.fps) fps")
            return
        }

        let output = CaptureOutput { [weak self] pb in self?.captured(pb) }
                                       onStop: { [weak self] err in self?.captureStopped(err) }
        let s = SCStream(filter: filter, configuration: cfg, delegate: output)
        try s.addStreamOutput(output, type: .screen, sampleHandlerQueue: DispatchQueue(label: "androidfinder.capture", qos: .userInteractive))
        try awaitSCK { try await s.startCapture() }
        stream = s
        sink = output
        cond.lock()
        if latest == nil, let pb = firstPB { latest = pb; cond.signal() }
        cond.unlock()
    }

    private var synthetic: SyntheticSource?

    private func stopCapture() {
        if let s = stream { try? awaitSCK { try await s.stopCapture() } }
        stream = nil
        sink = nil
        synthetic?.stop()
        synthetic = nil
    }

    private func captured(_ pb: CVPixelBuffer) {
        let now = DispatchTime.now().uptimeNanoseconds
        cond.lock()
        if latest != nil { stDropped += 1; stDroppedTotal += 1 }
        latest = pb
        stCaptured += 1
        if lastCapturedNs != 0 {
            let gap = Double(now &- lastCapturedNs) / 1e6
            stCaptureGapMaxMs = max(stCaptureGapMaxMs, gap)
            if gap > 25 && gap < 1000 { stCaptureStutters += 1 }
        }
        lastCapturedNs = now
        cond.signal()
        cond.unlock()
    }

    /// ScreenCaptureKit stopped on its own. SCStreamErrorDomain -3815 ("Failed to find any displays")
    /// means the virtual display itself was removed.
    private func captureStopped(_ error: Error) {
        let ns = error as NSError
        if ns.domain == SCStreamErrorDomain && ns.code == SCStreamError.Code.noCaptureSource.rawValue {
            cond.lock(); displayLost = true; cond.unlock()
        }
        fail("capture stopped: \(error)")
    }

    /// Set when capture reports the display gone; finish() then tells the host to drop it.
    private var displayLost = false

    private func finish() {
        setAudio(false, notify: false)
        stopCapture()
        retireEncoder()
        injector.releaseAll()
        sock.shutdown()
        stopCursor()
        cond.lock(); let d = display; display = nil; let lost = displayLost; cond.unlock()
        d?.onModeChange = nil
        if lost { host.invalidateDisplay() }
    }

    /// Drop the encoder and any frames still inside it. The generation bump happens first (under
    /// videoLock), so the late callbacks are discarded. The encoder is flushed and invalidated here, on
    /// the session thread: left to its last reference, it could be torn down inside one of its own
    /// VideoToolbox callbacks, which crashes VideoToolbox.
    private func retireEncoder() {
        videoLock.lock()
        cond.lock()
        encoderGeneration += 1
        encoding = 0
        cond.unlock()
        videoLock.unlock()
        let old = encoder
        encoder = nil
        old?.invalidate()
    }

    /// Session thread: a fresh encoder for the same stream (VideoToolbox applies real-time mode only
    /// to a new compression session). Same codec, so no STREAM_START: the next frame is a keyframe
    /// carrying its parameter sets in-band.
    private func rebuildEncoder() {
        retireEncoder()
        do {
            let enc = try config.makeEncoder(presetOverride: opts.presetOverride, crfOverride: opts.crfOverride)
            if let vt = enc as? VTEncoder { vt.realTime = opts.savingBattery || realTimeForCapacity }
            encoder = enc
        } catch {
            fail("encoder: \(error)")
            return
        }
        cond.lock()
        outstanding.removeAll()
        keyframeRequested = true
        cond.unlock()
    }

    // MARK: reader

    private func readerLoop() {
        while true {
            let msg: (WireMsg?, Data)
            do { msg = try StreamHost.readMessage(sock) } catch {
                fail(Self.describe(error))
                return
            }
            let p = msg.1
            let handleStart = DispatchTime.now().uptimeNanoseconds
            defer {
                let ms = Double(DispatchTime.now().uptimeNanoseconds - handleStart) / 1e6
                let isInput = msg.0 == .mouse || msg.0 == .scroll || msg.0 == .pen
                cond.lock()
                if isInput {
                    stInput += 1
                    let now = DispatchTime.now().uptimeNanoseconds
                    if lastInputNs != 0 { let g = Double(now &- lastInputNs) / 1e6; if g < 1000 { stInputGapMaxMs = max(stInputGapMaxMs, g) } }
                    lastInputNs = now
                }
                stHandleMaxMs = max(stHandleMaxMs, ms)
                cond.unlock()
                if isInput { DisplayPacer.shared.poke() }   // keep macOS composing the tablet at full rate
            }
            switch msg.0 {
            case .frameDone where p.count >= 8:
                let seq = p.le(UInt32.self, at: 0)
                let decodeUs = p.le(UInt32.self, at: 4)
                cond.lock()
                if let sent = outstanding.removeValue(forKey: seq) {
                    stRtt.append(Double(DispatchTime.now().uptimeNanoseconds - sent) / 1e6)
                    stAcks += 1
                    if decodeUs > 0 { stDecode.append(Double(decodeUs) / 1000) }
                }
                cond.signal()
                cond.unlock()
            case .keyframeRequest:
                cond.lock(); keyframeRequested = true; cond.signal(); cond.unlock()
            case .config:
                if let j = StreamHost.json(p) {
                    cond.lock()
                    var c = pendingConfig ?? config
                    c.merge(json: j)
                    pendingConfig = c.sanitised()
                    cond.signal()
                    cond.unlock()
                }
            case .mouse where p.count >= 6:
                injector.mouse(action: p[p.startIndex], button: p[p.startIndex + 1],
                               x: p.le(UInt16.self, at: 2), y: p.le(UInt16.self, at: 4))
            case .scroll where p.count >= 5:
                // Stream pixels -> display points (they differ with the text size).
                cond.lock(); let streamW = config.width; cond.unlock()
                let b = injector.displayID != 0 ? CGDisplayBounds(injector.displayID) : .zero
                let k = streamW > 0 ? Double(b.width) / Double(streamW) : 1
                injector.scroll(dx: Int((Double(Int16(bitPattern: p.le(UInt16.self, at: 0))) * k).rounded()),
                                dy: Int((Double(Int16(bitPattern: p.le(UInt16.self, at: 2))) * k).rounded()),
                                phase: p[p.startIndex + 4])
            case .pen where p.count >= 11:   // u8 flags, u16 x, y, pressure, i16 tiltX, tiltY
                injector.pen(flags: p[p.startIndex], x: p.le(UInt16.self, at: 1), y: p.le(UInt16.self, at: 3),
                             pressure: p.le(UInt16.self, at: 5),
                             tiltX: Int16(bitPattern: p.le(UInt16.self, at: 7)),
                             tiltY: Int16(bitPattern: p.le(UInt16.self, at: 9)))
            case .hello:
                // The tablet restarted its session (accessory links outlive sessions).
                if let j = StreamHost.json(p) {
                    var c = TabletConfig()
                    c.merge(json: j)
                    if let forced = opts.codecOverride { c.codec = forced }
                    if opts.benchmark { c.benchmark = true }
                    cond.lock(); pendingConfig = c.sanitised(); pendingHello = true; cond.signal(); cond.unlock()
                }
            case .bye:
                fail("the tablet ended the session")
            default:
                break   // PING, unknown types
            }
        }
    }

    private static func describe(_ error: Error) -> String {
        if let s = error as? SocketError {
            switch s {
            case .eof: return "the tablet closed the connection"
            case .io(let e) where e == EAGAIN || e == EWOULDBLOCK: return "the tablet stopped responding (5 s)"
            default: return "\(s)"
            }
        }
        return "\(error)"
    }

    // MARK: cursor + keepalive

    /// Set by start() (new display / geometry): resend position and shape.
    private var cursorReset = true
    /// Pointer moves arrive from SystemMonitor's event tap (or, without it, a timer at the stream
    /// rate) on cursorQueue, and go out at most once per stream frame, the newest position winning.
    private let cursorQueue = DispatchQueue(label: "androidfinder.cursor", qos: .userInteractive)
    private var cursorObserver: UUID?
    private var cursorTimer: DispatchSourceTimer?
    // cursorQueue only:
    private var lastPos: (Int32, Int32, Bool)?
    private var lastShape = 0
    private var shapeCheckedNs: UInt64 = 0
    private var lastCursorSendNs: UInt64 = 0
    /// Largest interval between cursor positions sent while the pointer moves (cond).
    private var stCursorGapMaxMs = 0.0
    private var pendingPoint: CGPoint?
    private var trailingScheduled = false
    private var batteryHintSent = false

    private func startCursor() {
        let monitor = SystemMonitor.shared
        monitor.retryPointerEventsIfNeeded()
        if monitor.pointerEventsAvailable {
            cursorObserver = monitor.addPointerObserver { [weak self] p in
                self?.cursorQueue.async { self?.pointerMoved(p) }
            }
        } else {
            cond.lock(); let fps = max(1, config.fps); cond.unlock()
            let t = DispatchSource.makeTimerSource(queue: cursorQueue)
            t.schedule(deadline: .now(), repeating: 1.0 / Double(fps), leeway: .milliseconds(2))
            t.setEventHandler { [weak self] in
                if let p = CGEvent(source: nil)?.location { self?.pointerMoved(p) }
            }
            t.resume()
            cursorTimer = t
        }
        refreshCursor()
    }

    private func stopCursor() {
        if let id = cursorObserver { SystemMonitor.shared.removeObserver(id); cursorObserver = nil }
        cursorTimer?.cancel()
        cursorTimer = nil
        cursorQueue.sync {}
    }

    /// Send the current position and shape now (session start, new display).
    private func refreshCursor() {
        cursorQueue.async { [weak self] in
            guard let self, let p = CGEvent(source: nil)?.location else { return }
            self.pendingPoint = p
            self.flushCursor(DispatchTime.now().uptimeNanoseconds, checkShape: true)
        }
    }

    /// cursorQueue. At most one position per stream frame: inside the interval the newest point waits
    /// for a single trailing send (which also covers moves arriving while it is pending).
    private func pointerMoved(_ p: CGPoint) {
        pendingPoint = p
        if trailingScheduled { return }
        cond.lock(); let fps = max(1, config.fps); cond.unlock()
        let interval = UInt64(1_000_000_000 / fps)
        let now = DispatchTime.now().uptimeNanoseconds
        if now &- lastCursorSendNs >= interval {
            flushCursor(now, checkShape: false)
            return
        }
        trailingScheduled = true
        let wait = Int(lastCursorSendNs &+ interval &- now)
        cursorQueue.asyncAfter(deadline: .now() + .nanoseconds(wait)) { [weak self] in
            guard let self else { return }
            self.trailingScheduled = false
            self.flushCursor(DispatchTime.now().uptimeNanoseconds, checkShape: false)
        }
    }

    /// cursorQueue: send the newest pointer position, and the shape when it changed (checked at most
    /// 10×/s while moving, and once a second from the session tick for changes without movement).
    private func flushCursor(_ now: UInt64, checkShape: Bool) {
        cond.lock()
        let d = display
        let streamW = config.width
        let reset = cursorReset
        cursorReset = false
        let dead = failure != nil
        cond.unlock()
        if dead { return }
        if reset { lastPos = nil; lastShape = 0; shapeCheckedNs = 0 }
        guard let d, streamW > 0 else { return }
        let b = d.bounds
        let scale = b.width > 0 ? Double(streamW) / Double(b.width) : 1
        if checkShape || now &- shapeCheckedNs > 100_000_000 {
            shapeCheckedNs = now
            if let shape = CursorTracker.current(scale: scale), shape.hash != lastShape {
                lastShape = shape.hash
                var pl = Data(capacity: 8 + shape.rgba.count)
                pl.le(UInt16(shape.width)); pl.le(UInt16(shape.height))
                pl.le(UInt16(shape.hotX)); pl.le(UInt16(shape.hotY))
                pl.append(contentsOf: shape.rgba)
                do { try send(.cursorShape, pl) } catch { fail("send failed: \(error)"); return }
            }
        }
        guard let loc = pendingPoint else { return }
        pendingPoint = nil
        let inside = b.contains(loc)
        let x = Int32(((loc.x - b.minX) * scale).rounded())
        let y = Int32(((loc.y - b.minY) * scale).rounded())
        if let last = lastPos, last.0 == x, last.1 == y, last.2 == inside { return }
        // Positions on other screens need no updates beyond the transition.
        if inside { DisplayPacer.shared.poke() }   // the Mac's own pointer is working on the tablet
        if inside || lastPos?.2 != false {
            var pl = Data(capacity: 9)
            pl.le(x); pl.le(y); pl.append(inside ? 1 : 0)
            do { try send(.cursorPos, pl) } catch { fail("send failed: \(error)"); return }
            if lastCursorSendNs != 0 {
                let gap = Double(now &- lastCursorSendNs) / 1e6
                if gap < 1000 { cond.lock(); stCursorGapMaxMs = max(stCursorGapMaxMs, gap); cond.unlock() }
            }
            lastCursorSendNs = now
        }
        lastPos = (x, y, inside)
    }

    /// Once a second from the session loop: keepalive, cursor shape without movement, battery hint.
    private func secondTick() {
        writeLock.lock()
        let idle = Date().timeIntervalSince(lastWrite)
        writeLock.unlock()
        if idle > 1.0 {
            do { try send(.ping, Data()) } catch { fail("send failed: \(error)"); return }
        }
        cursorQueue.async { [weak self] in
            self?.flushCursor(DispatchTime.now().uptimeNanoseconds, checkShape: true)
        }
        cond.lock(); let codec = config.codec; cond.unlock()
        let saving = opts.savingBattery
        if saving && codec == "av1" && !batteryHintSent {
            batteryHintSent = true
            sendNotice("info", "This Mac is on battery: HEVC or H.264 use about 85% less Mac CPU than AV1. "
                + "You can change Codec in the AndroidFinder settings.")
            log("battery: suggested a hardware codec to the tablet")
        } else if !saving {
            batteryHintSent = false
        }
    }

    // MARK: stats

    private func publishStats(interval: Double) {
        cond.lock()
        func pct(_ a: [Double], _ q: Double) -> Double {
            guard !a.isEmpty else { return 0 }
            let s = a.sorted()
            return s[min(s.count - 1, Int(Double(s.count - 1) * q))]
        }
        var snap = StatsSnapshot()
        snap.framesSent = stSentTotal
        snap.sentPerSec = Double(stSent) / interval
        snap.acksPerSec = Double(stAcks) / interval
        snap.ackP50Ms = pct(stRtt, 0.5)
        snap.ackP95Ms = pct(stRtt, 0.95)
        snap.encodeAvgMs = stEncode.isEmpty ? 0 : stEncode.reduce(0, +) / Double(stEncode.count)
        snap.decodeAvgMs = stDecode.isEmpty ? 0 : stDecode.reduce(0, +) / Double(stDecode.count)
        if stRtt.count >= 10 {   // enough motion to measure; an idle screen keeps the last size
            let busyMs = snap.encodeAvgMs + snap.ackP50Ms
            neededWindow = Int((Double(config.fps) * busyMs / 1000 * 1.25).rounded(.up))
        }
        // The default (non-real-time) mode encodes faster per frame until the load exceeds it, then
        // falls far behind (2960x1848@120: 39 ms, ~75 fps; real-time: 16.6 ms, full rate). Over two
        // frame intervals per frame, switch for the rest of the session (a new encoder, after unlock).
        var rebuildForRealTime = false
        if !realTimeForCapacity, !opts.savingBattery, encoder is VTEncoder, stEncode.count >= 20,
           snap.encodeAvgMs > 2 * 1000 / Double(max(1, config.fps)) {
            realTimeForCapacity = true
            rebuildForRealTime = true
            log(String(format: "encoder: %.1f ms a frame is too slow for %d Hz, switching to real-time mode",
                       snap.encodeAvgMs, config.fps))
        }
        snap.inFlight = outstanding.count
        snap.maxInFlight = window
        snap.droppedSource = stDropped
        snap.droppedSourceTotal = stDroppedTotal
        snap.streamW = config.width
        snap.streamH = config.height
        snap.fps = config.fps
        snap.bytesPerSec = Double(stBytes) / interval
        // publishStats runs on the session thread, the only writer of `encoder`.
        snap.bitrateBps = (encoder?.bitrateKbps ?? 0) * 1000
        snap.codecName = encoder?.name ?? ""
        snap.uptime = Date().timeIntervalSince(sessionStart)
        snap.tabletName = config.device
        snap.quality = config.quality
        snap.decoderName = config.decoder
        let captured = stCaptured
        let encodeP95 = pct(stEncode, 0.95)
        let decodeP95 = pct(stDecode, 0.95)
        let input = stInput, handleMax = stHandleMaxMs, win = window, inputGap = stInputGapMaxMs, cursorGap = stCursorGapMaxMs
        let captureGap = stCaptureGapMaxMs, sendGap = stSendGapMaxMs, stutters = stCaptureStutters
        let preset = (encoder as? AV1Encoder)?.settings.preset ?? 0
        stCaptured = 0; stDropped = 0; stSent = 0; stAcks = 0; stBytes = 0; stInput = 0; stHandleMaxMs = 0
        stCaptureGapMaxMs = 0; stSendGapMaxMs = 0; stCaptureStutters = 0; stInputGapMaxMs = 0; stCursorGapMaxMs = 0
        stRtt.removeAll(keepingCapacity: true); stEncode.removeAll(keepingCapacity: true)
        stDecode.removeAll(keepingCapacity: true)
        cond.unlock()
        if captured > 0 || snap.sentPerSec > 0 || cursorGap > 0 {
            log(String(format: "[stream] %dx%d@%d captured %d/s sent %.0f/s acks %.0f/s | rtt p50 %.1f p95 %.1f ms | encode %.1f ms | decode %.1f p95 %.1f ms | %.1f Mbit/s | dropped %d | window %d | max gap capture %.0f send %.0f ms, capture stutters %d | cursor max gap %.0f ms | input %d/s, max gap %.0f ms, handling max %.1f ms",
                       snap.streamW, snap.streamH, snap.fps, captured, snap.sentPerSec, snap.acksPerSec,
                       snap.ackP50Ms, snap.ackP95Ms, snap.encodeAvgMs, snap.decodeAvgMs, decodeP95, snap.actualMbps,
                       snap.droppedSource, win, captureGap, sendGap, stutters, cursorGap, input, inputGap, handleMax))
        }
        host.publish(stats: snap)
        // Lets the tablet tell a Mac-side limit (encode) from its own (decode) in its capability check.
        let hostStats: [String: Any] = [
            "encodeMs": (snap.encodeAvgMs * 10).rounded() / 10, "encodeP95Ms": (encodeP95 * 10).rounded() / 10,
            "capturedFps": captured, "sentFps": Int(snap.sentPerSec.rounded()),
            "droppedFps": snap.droppedSource, "mbps": (snap.actualMbps * 10).rounded() / 10, "preset": preset,
        ]
        if let d = try? JSONSerialization.data(withJSONObject: hostStats) { try? send(.hostStats, d) }
        if rebuildForRealTime { rebuildEncoder() }
    }
}

// MARK: - benchmark source

/// Full-motion test content: the source NV12 picture scrolled a few rows per frame, emitted at a
/// fixed rate. Every frame differs, so encoder and decoder work as hard as on continuous motion.
private final class SyntheticSource: @unchecked Sendable {
    private let lock = NSLock()
    private var running = true

    init(source: CVPixelBuffer, width: Int, height: Int, fps: Int, emit: @escaping (CVPixelBuffer) -> Void) {
        var pool: CVPixelBufferPool?
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 6] as CFDictionary, attrs as CFDictionary, &pool)
        Thread.detachNewThread { [self] in
            guard let pool else { return }
            let period = 1.0 / Double(max(1, fps))
            let step = max(2, (height / 120) & ~1)       // even, so chroma rows stay aligned
            var offset = 0
            var next = Date()
            while isRunning {
                var out: CVPixelBuffer?
                if CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let out {
                    Self.scroll(source, into: out, rows: height, offset: offset)
                    emit(out)
                }
                offset = (offset + step) % height
                next = next.addingTimeInterval(period)
                let wait = next.timeIntervalSinceNow
                if wait > 0 { Thread.sleep(forTimeInterval: wait) } else { next = Date() }
            }
        }
    }

    private var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    func stop() { lock.lock(); running = false; lock.unlock() }

    private static func scroll(_ src: CVPixelBuffer, into dst: CVPixelBuffer, rows: Int, offset: Int) {
        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(dst, [])
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
        }
        for plane in 0..<2 {
            guard let s = CVPixelBufferGetBaseAddressOfPlane(src, plane),
                  let d = CVPixelBufferGetBaseAddressOfPlane(dst, plane) else { continue }
            let sStride = CVPixelBufferGetBytesPerRowOfPlane(src, plane)
            let dStride = CVPixelBufferGetBytesPerRowOfPlane(dst, plane)
            let h = min(CVPixelBufferGetHeightOfPlane(src, plane), CVPixelBufferGetHeightOfPlane(dst, plane))
            let bytes = min(sStride, dStride)
            let off = plane == 0 ? offset : offset / 2
            for r in 0..<h {
                memcpy(d.advanced(by: r * dStride), s.advanced(by: ((r + off) % h) * sStride), bytes)
            }
        }
    }
}

// MARK: - ScreenCaptureKit output

private final class CaptureOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    private let onFrame: (CVPixelBuffer) -> Void
    private let onStop: (Error) -> Void

    init(_ onFrame: @escaping (CVPixelBuffer) -> Void, onStop: @escaping (Error) -> Void) {
        self.onFrame = onFrame
        self.onStop = onStop
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        // Idle/blank status buffers carry no new picture.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]],
           let raw = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: raw), status != .complete {
            return
        }
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        onFrame(pb)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStop(error)
    }
}

/// ScreenCaptureKit is async; the engine threads are not.
private final class SCKResultBox<T>: @unchecked Sendable { var value: Result<T, Error>? }

func awaitSCK<T>(_ op: @escaping () async throws -> T) throws -> T {
    let sem = DispatchSemaphore(value: 0)
    let box = SCKResultBox<T>()
    Task.detached {
        do { box.value = .success(try await op()) } catch { box.value = .failure(error) }
        sem.signal()
    }
    guard sem.wait(timeout: .now() + 10) == .success, let v = box.value else {
        throw NSError(domain: "AV1", code: 9, userInfo: [NSLocalizedDescriptionKey: "ScreenCaptureKit call timed out"])
    }
    return try v.get()
}

// MARK: - cursor bitmap

enum CursorTracker {
    struct Shape { let width: Int; let height: Int; let hotX: Int; let hotY: Int; let rgba: [UInt8]; let hash: Int }

    /// The system-wide cursor (not this app's), rendered at `scale` stream pixels per point,
    /// premultiplied RGBA.
    static func current(scale: Double) -> Shape? {
        guard let cursor = NSCursor.currentSystem else { return nil }
        let image = cursor.image
        let w = max(1, min(256, Int((image.size.width * scale).rounded())))
        let h = max(1, min(256, Int((image.size.height * scale).rounded())))
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let ok: Bool = rgba.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                          | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            ctx.interpolationQuality = .high
            let gc = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = gc
            image.draw(in: NSRect(x: 0, y: 0, width: w, height: h))
            NSGraphicsContext.restoreGraphicsState()
            return true
        }
        guard ok else { return nil }
        var hash = 1469598103934665603 &* (w &+ 31 &* h)
        for i in stride(from: 0, to: rgba.count, by: 4) { hash = (hash ^ Int(rgba[i + 3]) ^ Int(rgba[i]) << 8) &* 1099511628211 }
        let hot = cursor.hotSpot
        return Shape(width: w, height: h,
                     hotX: min(w - 1, max(0, Int((hot.x * scale).rounded()))),
                     hotY: min(h - 1, max(0, Int((hot.y * scale).rounded()))),
                     rgba: rgba, hash: hash)
    }
}

// MARK: - CLI

/// `AndroidFinder --cli | <host[:port]>... [--usb] [--wifi] [--service] [--seconds N] [--window N]
///  [--preset N] [--crf N] [--codec av1|hevc|h264] [--benchmark] [--no-inject] [--tablet-port N]
///  [--no-battery-saver] [--assume-battery]`: engines run from the command line (tests and
///  diagnostics), one per tablet. `--cli` alone = every USB tablet; addresses = only those tablets
///  unless --usb / --wifi add discovery. Without arguments the app starts as the menu-bar app.
func parseHostOptions(_ args: [String]) -> HostOptions? {
    var o = HostOptions()
    o.service = false
    o.useUSB = false
    o.useWiFi = false
    var discovery = false
    var i = 0
    while i < args.count {
        let a = args[i]
        func next() -> String? {
            i += 1
            return i < args.count ? args[i] : nil
        }
        switch a {
        case "--cli": break
        case "--usb": o.useUSB = true; discovery = true
        case "--no-accessory": o.useAccessory = false
        case "--wifi": o.useWiFi = true; discovery = true
        case "--service": o.service = true
        case "--seconds": o.seconds = Double(next() ?? "") ?? 0
        case "--window": o.window = max(1, min(4, Int(next() ?? "") ?? 2))
        case "--tablet-port": o.tabletPort = Int(next() ?? "") ?? o.tabletPort
        case "--preset": o.presetOverride = Int(next() ?? "")
        case "--crf": o.crfOverride = Int(next() ?? "")
        case "--codec":
            guard let v = next(), ["av1", "hevc", "h264"].contains(v) else { log("error: --codec av1|hevc|h264"); return nil }
            o.codecOverride = v
        case "--no-inject": o.inject = false
        case "--benchmark": o.benchmark = true
        case "--no-battery-saver": o.batterySaver = false
        case "--assume-battery": o.assumeBattery = true
        default:
            if a.hasPrefix("-") { log("error: unknown option \(a)"); return nil }
            o.addresses.append(a)
        }
        i += 1
    }
    if o.addresses.isEmpty && !discovery { o.useUSB = true }
    return o
}
