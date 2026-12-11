// ScreenCaptureKitFrameGaps.swift — ScreenCaptureKit periodically skips ~60 ms of frames while the
// captured content changes at a steady 120 Hz. Public APIs only.
//
// Build and run (Terminal needs Screen Recording permission: System Settings → Privacy & Security →
// Screen & System Audio Recording):
//   swiftc -O ScreenCaptureKitFrameGaps.swift -o ScreenCaptureKitFrameGaps \
//       -framework AppKit -framework QuartzCore -framework ScreenCaptureKit -framework CoreMedia
//   ./ScreenCaptureKitFrameGaps          # 20 s
//
// The program animates a square on the main display, driven by that display's CADisplayLink at
// 120 Hz (every refresh moves it, so every refresh is a new frame), and captures the same display with
// an SCStream (minimumFrameInterval 1/240 s, so the frame-rate cap is not the limit; queueDepth 8).
// It reports, per second and in total:
//   - animation: refresh intervals of the animation itself (shows the content really changed on every
//     refresh: no gap > 25 ms),
//   - capture:   intervals between complete frames delivered by ScreenCaptureKit (gaps > 25 ms are
//     content updates that were never delivered).

import AppKit
import CoreMedia
import QuartzCore
import ScreenCaptureKit

let seconds = CommandLine.arguments.count > 1 ? Double(CommandLine.arguments[1])! : 20
let t0 = CACurrentMediaTime()

/// Interval statistics for one series of events.
final class Series {
    let name: String
    private let lock = NSLock()
    private var last = 0.0
    private(set) var count = 0, gaps = 0, worst = 0.0
    private var secCount = 0, secGaps = 0, secWorst = 0.0
    init(_ name: String) { self.name = name }

    func note(_ now: Double) {
        lock.lock(); defer { lock.unlock() }
        if last > 0 {
            let d = now - last
            count += 1; secCount += 1
            worst = max(worst, d); secWorst = max(secWorst, d)
            if d > 0.025 { gaps += 1; secGaps += 1 }
        }
        last = now
    }

    func takeSecond() -> String {
        lock.lock(); defer { lock.unlock() }
        let s = String(format: "%@ %3d/s, gaps > 25 ms: %d, worst %3.0f ms", name, secCount, secGaps, secWorst * 1000)
        secCount = 0; secGaps = 0; secWorst = 0
        return s
    }
}

let animation = Series("animation")
let capture = Series("capture  ")

// MARK: - content: a square moved on every refresh of the main display

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let screen = NSScreen.main!
let frame = NSRect(x: screen.frame.minX + 100, y: screen.frame.minY + 100,
                   width: screen.frame.width - 200, height: screen.frame.height - 200)
let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
window.level = .floating
let view = NSView(frame: NSRect(origin: .zero, size: frame.size))
view.wantsLayer = true
view.layer?.backgroundColor = NSColor.white.cgColor
window.contentView = view
window.orderFrontRegardless()
let square = CALayer()
square.backgroundColor = NSColor.systemRed.cgColor
square.frame = CGRect(x: 0, y: 0, width: 200, height: 200)
view.layer?.addSublayer(square)

final class Animator: NSObject {
    @objc func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        let t = now - t0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        square.position = CGPoint(x: frame.width / 2 + (frame.width / 2 - 150) * cos(t * 2),
                                  y: frame.height / 2 + (frame.height / 2 - 150) * sin(t * 2))
        CATransaction.commit()
        animation.note(now)
    }
}
let animator = Animator()
let link = view.displayLink(target: animator, selector: #selector(Animator.tick(_:)))
link.preferredFrameRateRange = CAFrameRateRange(minimum: 120, maximum: 120, preferred: 120)
link.add(to: .main, forMode: .common)

// MARK: - capture of the same display

final class Output: NSObject, SCStreamOutput {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                  as? [[SCStreamFrameInfo: Any]])?.first,
              (info[.status] as? Int) == SCFrameStatus.complete.rawValue else { return }
        capture.note(CACurrentMediaTime())
    }
}
let output = Output()
var stream: SCStream?

Task { @MainActor in
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! NSNumber).uint32Value
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            print("display not found"); exit(1)
        }
        let config = SCStreamConfiguration()
        config.width = display.width * 2      // pixels on a Retina display
        config.height = display.height * 2
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.showsCursor = false
        config.queueDepth = 8
        config.minimumFrameInterval = CMTime(value: 1, timescale: 240)
        let s = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: config, delegate: nil)
        try s.addStreamOutput(output, type: .screen, sampleHandlerQueue: DispatchQueue(label: "capture", qos: .userInteractive))
        try await s.startCapture()
        stream = s
        print("macOS \(ProcessInfo.processInfo.operatingSystemVersionString); capturing display \(displayID) "
              + "(\(config.width)x\(config.height)) for \(Int(seconds)) s while animating it at 120 Hz")
    } catch {
        print("capture failed: \(error) (Screen Recording permission for Terminal?)"); exit(1)
    }
}

// MARK: - report

Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
    print("\(animation.takeSecond())   |   \(capture.takeSecond())")
}
DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 1) {
    print("--- total over \(Int(seconds)) s")
    for s in [animation, capture] {
        print(String(format: "%@ %5d intervals, %3d gaps > 25 ms, worst %.0f ms", s.name, s.count, s.gaps, s.worst * 1000))
    }
    exit(0)
}
app.run()
