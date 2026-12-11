//
//  SystemMonitor.swift — process-wide watchers shared by every tablet session, on one background
//  thread with its own run loop:
//
//    * pointer movement, from a listen-only CGEvent tap: sessions are told when the pointer moves
//      instead of each polling it at 125 Hz, so the Mac can sleep while nothing happens;
//    * the power source (battery vs. adapter), from IOKit power-source notifications.
//
//  Without the tap, sessions fall back to sampling the pointer at their stream rate. The tap is only
//  created with Accessibility (or Input Monitoring): without either, macOS still creates it but never
//  delivers an event, so the tablet's cursor would freeze at its first position.
//

import ApplicationServices
import Foundation
import CoreGraphics
import IOKit.ps

final class SystemMonitor: @unchecked Sendable {
    static let shared = SystemMonitor()

    private let lock = NSLock()
    private var pointerObservers: [UUID: (CGPoint) -> Void] = [:]
    private var powerObservers: [UUID: (Bool) -> Void] = [:]
    private var started = false
    private var tapRunning = false
    private var tap: CFMachPort?
    private var battery = SystemMonitor.readOnBattery()
    private var runLoop: CFRunLoop?

    /// The Mac is running on battery power.
    var onBattery: Bool { start(); lock.lock(); defer { lock.unlock() }; return battery }

    /// Pointer movement is delivered by the event tap (false: sessions must sample it themselves).
    var pointerEventsAvailable: Bool { start(); lock.lock(); defer { lock.unlock() }; return tapRunning }

    /// `handler` runs on the monitor thread for every pointer move or drag: keep it cheap.
    func addPointerObserver(_ handler: @escaping (CGPoint) -> Void) -> UUID {
        start()
        let id = UUID()
        lock.lock(); pointerObservers[id] = handler; lock.unlock()
        return id
    }

    /// `handler(onBattery)` runs on the monitor thread when the power source changes.
    func addPowerObserver(_ handler: @escaping (Bool) -> Void) -> UUID {
        start()
        let id = UUID()
        lock.lock(); powerObservers[id] = handler; lock.unlock()
        return id
    }

    func removeObserver(_ id: UUID) {
        lock.lock()
        pointerObservers[id] = nil
        powerObservers[id] = nil
        lock.unlock()
    }

    /// Try the event tap again if it could not be created earlier (Accessibility granted since).
    func retryPointerEventsIfNeeded() {
        start()
        lock.lock(); let rl = tapRunning ? nil : runLoop; lock.unlock()
        guard let rl else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue) { [self] in
            lock.lock(); let running = tapRunning; lock.unlock()
            if !running { installTap() }
        }
        CFRunLoopWakeUp(rl)
    }

    // MARK: thread

    private func start() {
        lock.lock()
        if started { lock.unlock(); return }
        started = true
        lock.unlock()
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            lock.lock(); runLoop = CFRunLoopGetCurrent(); lock.unlock()
            installTap()
            installPowerSource()
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "androidfinder.system-monitor"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
    }

    private func installTap() {
        guard AXIsProcessTrusted() || CGPreflightListenEventAccess() else {
            log("pointer events unavailable (no Accessibility yet): cursor sampled at the stream rate")
            return
        }
        let types: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap,
                                           options: .listenOnly, eventsOfInterest: mask,
                                           callback: systemMonitorTapCallback, userInfo: me) else {
            log("pointer events unavailable (event tap refused): cursor sampled at the stream rate")
            return
        }
        let source = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        lock.lock(); tap = port; tapRunning = true; lock.unlock()
    }

    fileprivate func tapEvent(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock(); let port = tap; lock.unlock()
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return
        }
        let p = event.location
        lock.lock(); let handlers = Array(pointerObservers.values); lock.unlock()
        for h in handlers { h(p) }
    }

    private func installPowerSource() {
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard let source = IOPSNotificationCreateRunLoopSource(systemMonitorPowerCallback, me)?
                .takeRetainedValue() else { return }
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .defaultMode)
    }

    fileprivate func powerChanged() {
        let now = Self.readOnBattery()
        lock.lock()
        let changed = now != battery
        battery = now
        let handlers = Array(powerObservers.values)
        lock.unlock()
        guard changed else { return }
        log("power source: \(now ? "battery" : "power adapter")")
        for h in handlers { h(now) }
    }

    private static func readOnBattery() -> Bool {
        guard let type = IOPSGetProvidingPowerSourceType(nil)?.takeUnretainedValue() else { return false }
        return (type as String) == kIOPMBatteryPowerKey
    }
}

private func systemMonitorTapCallback(_ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent,
                                      _ userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if let userInfo {
        Unmanaged<SystemMonitor>.fromOpaque(userInfo).takeUnretainedValue().tapEvent(type, event)
    }
    return Unmanaged.passUnretained(event)
}

private func systemMonitorPowerCallback(_ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    Unmanaged<SystemMonitor>.fromOpaque(context).takeUnretainedValue().powerChanged()
}
