//
//  DisplayPacer.swift — keeps macOS composing the tablet's display at full rate while it is in use.
//
//  WindowServer paces the virtual (tablet) display by the Mac's own screen. A ProMotion built-in
//  screen whose content is still drops its refresh rate, and window drags / pointer-driven updates
//  on the tablet then reach it at ~12 frames a second (measured, M1 Pro: continuous title-bar drag on
//  the tablet 10–14 composed frames/s, 8–9 gaps > 50 ms a second). A 1-pixel change on the built-in
//  screen every refresh lifts that to 63–87/s with 1–2 such gaps. A display link alone does not
//  (nothing drawn, no faster refresh). So while the tablet is in use (pointer over it, touch / pen
//  input from it) an invisible 1-pixel window there changes on every refresh; 20 s after the last
//  activity it stops, and the built-in screen idles again.
//

import AppKit
import QuartzCore

final class DisplayPacer: @unchecked Sendable {
    static let shared = DisplayPacer()

    private let lock = NSLock()
    private var lastActivity = 0.0          // ProcessInfo uptime; lock
    private var running = false             // pacing, or a start is queued on the main thread; lock

    // Main thread.
    private var window: NSWindow?
    private var view: NSView?
    private var link: CADisplayLink?
    private var flip = false
    private var lastTick = 0.0, lateTicks = 0, worstTickMs = 0.0, tickWindowStart = 0.0

    /// Long enough that a drag after a short pause (finger repositioned, a click, a look elsewhere)
    /// starts with the built-in screen already refreshing at full rate.
    private static let idleAfter = 20.0

    /// The tablet is being used (cheap; any thread, as often as events arrive).
    func poke() {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        lastActivity = now
        let start = !running
        running = true
        lock.unlock()
        guard start else { return }
        DispatchQueue.main.async { self.start() }
    }

    private func start() {
        // The built-in screen (the one whose refresh paces the tablet); else the main one.
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
                .map { CGDisplayIsBuiltin($0.uint32Value) != 0 } ?? false
        } ?? NSScreen.screens.first
        guard let screen else { lock.lock(); running = false; lock.unlock(); return }
        let w = NSWindow(contentRect: NSRect(x: screen.frame.minX, y: screen.frame.minY, width: 1, height: 1),
                         styleMask: .borderless, backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.ignoresMouseEvents = true
        w.hasShadow = false
        // On top of everything (an occluded window is not composited), in every Space.
        w.level = .screenSaver
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
        v.wantsLayer = true
        w.contentView = v
        w.orderFrontRegardless()
        window = w
        view = v
        let l = v.displayLink(target: self, selector: #selector(tick))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        l.add(to: .main, forMode: .common)
        link = l
    }

    /// Main thread, every refresh: an invisible change (two near-transparent shades), or stop when idle.
    @objc private func tick() {
        lock.lock()
        let idle = ProcessInfo.processInfo.systemUptime - lastActivity > Self.idleAfter
        if idle { running = false }
        lock.unlock()
        if idle { stop(); return }
        let now = ProcessInfo.processInfo.systemUptime
        // A late tick (main thread busy) lets the built-in screen slow down: say so.
        if lastTick > 0 {
            let gap = (now - lastTick) * 1000
            if gap > 25 { lateTicks += 1; worstTickMs = max(worstTickMs, gap) }
        }
        lastTick = now
        if now - tickWindowStart >= 1 {
            if lateTicks > 0 { log(String(format: "pacer: %d late tick(s) in the last second, worst %.0f ms", lateTicks, worstTickMs)) }
            lateTicks = 0; worstTickMs = 0; tickWindowStart = now
        }
        flip.toggle()
        view?.layer?.backgroundColor = NSColor(white: 0, alpha: flip ? 0.004 : 0.008).cgColor
    }

    /// Main thread. `running` was already cleared by tick (a poke since then has queued a new start).
    private func stop() {
        link?.invalidate()
        link = nil
        window?.orderOut(nil)
        window = nil
        view = nil
        lastTick = 0   // the next run's first tick is not "late"
    }
}
