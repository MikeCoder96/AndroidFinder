//
//  Injector.swift — tablet input (PROTOCOL.md MOUSE / SCROLL / PEN) posted as real CGEvents at the
//  HID tap, on the virtual display.
//
//  Coordinates are normalised 0…65535 over the video area, scaled onto the virtual display's
//  CGDisplayBounds. Accessibility (TCC) is a separate grant from Screen Recording: without it
//  CGEventPost is silently dropped, so untrusted events are logged instead of posted.
//

import Foundation
import AppKit
import CoreGraphics
import ApplicationServices

/// kCGEventMouseSubtypeTabletPoint.
private let mouseSubtypeTabletPoint: Int64 = 1
/// Arbitrary non-zero tablet device id so pressure-aware apps treat the pen as a tablet.
private let tabletDeviceID: Int64 = 0x5344

final class InputInjector {
    /// Injection requested and allowed for this session.
    var enabled: Bool
    /// The process is allowed to post events (Accessibility / post-event TCC).
    let postTrusted: Bool

    var displayID: CGDirectDisplayID = 0

    private var buttons: Set<UInt8> = []
    private var lastDown = (time: 0.0, point: CGPoint.zero, button: UInt8(255), count: 0)
    private var inMomentum = false
    private var penContact = false
    private var penBarrel = false

    init(enabled: Bool) {
        self.enabled = enabled
        postTrusted = AXIsProcessTrusted() || CGPreflightPostEventAccess()
    }

    /// Normalised 0…65535 over the video content -> global display coordinate. The display's bounds
    /// are read live: they change with the text size while the stream keeps its pixel size.
    func map(_ x: UInt16, _ y: UInt16) -> CGPoint? {
        guard displayID != 0 else { return nil }
        let b = CGDisplayBounds(displayID)
        guard b.width > 0, b.height > 0 else { return nil }
        return CGPoint(x: b.origin.x + Double(x) / 65535.0 * (b.width - 1),
                       y: b.origin.y + Double(y) / 65535.0 * (b.height - 1))
    }

    /// MOUSE: action 0 move / 1 down / 2 up; button 0 left / 1 right / 2 middle.
    /// Click counts are derived here (macOS only sees a double-click when clickState says so).
    func mouse(action: UInt8, button: UInt8, x: UInt16, y: UInt16) {
        guard enabled, let p = map(x, y) else { return }
        guard postTrusted else { noteUntrusted("mouse action=\(action) button=\(button) at \(p)"); return }
        let (cgButton, downType, upType, _) = InputInjector.types(for: button)
        switch action {
        case 1:
            let now = ProcessInfo.processInfo.systemUptime
            let last = lastDown
            let near = abs(last.point.x - p.x) <= 8 && abs(last.point.y - p.y) <= 8
            let count = (last.button == button && near && now - last.time <= NSEvent.doubleClickInterval)
                ? last.count + 1 : 1
            lastDown = (now, p, button, count)
            buttons.insert(button)
            post(downType, at: p, button: cgButton, clickCount: count)
        case 2:
            buttons.remove(button)
            post(upType, at: p, button: cgButton,
                 clickCount: lastDown.button == button ? lastDown.count : 1)
        default:
            // A move while a button is held must be a *dragged* event: apps ignore plain mouseMoved
            // for drags (window moves, selections, sliders).
            if let held = buttons.first {
                let (b, _, _, drag) = InputInjector.types(for: held)
                post(drag, at: p, button: b, clickCount: lastDown.count)
            } else {
                post(.mouseMoved, at: p, button: .left, clickCount: 0)
            }
        }
    }

    /// SCROLL: dx/dy are finger movement in display points (content follows the finger).
    /// phase 0 discrete, 1 began, 2 changed, 3 ended, 4 momentum, 5 momentum ended.
    func scroll(dx: Int, dy: Int, phase: UInt8) {
        guard enabled else { return }
        guard postTrusted else { noteUntrusted("scroll dx=\(dx) dy=\(dy) phase=\(phase)"); return }
        guard let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                               wheel1: Int32(clamping: dy), wheel2: Int32(clamping: dx), wheel3: 0) else { return }
        ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        // kCGScrollPhase*: began 1, changed 2, ended 4. kCGMomentumScrollPhase*: begin 1, continue 2, end 3.
        var scrollPhase: Int64 = 0
        var momentumPhase: Int64 = 0
        switch phase {
        case 1: scrollPhase = 1; inMomentum = false
        case 2: scrollPhase = 2
        case 3: scrollPhase = 4
        case 4: momentumPhase = inMomentum ? 2 : 1; inMomentum = true
        case 5: momentumPhase = 3; inMomentum = false
        default: break
        }
        ev.setIntegerValueField(.scrollWheelEventScrollPhase, value: scrollPhase)
        ev.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
        ev.post(tap: .cghidEventTap)
    }

    /// PEN: flags bit0 contact, bit1 in range, bit2 barrel, bit3 eraser; tilt in 1/100 degree.
    func pen(flags: UInt8, x: UInt16, y: UInt16, pressure: UInt16, tiltX: Int16, tiltY: Int16) {
        guard enabled, let p = map(x, y) else { return }
        guard postTrusted else { noteUntrusted("pen flags=\(flags) at \(p)"); return }
        let contact = flags & 0x01 != 0
        let barrel = flags & 0x04 != 0
        let pr = contact ? max(Double(pressure) / 65535.0, 0.01) : 0
        let tx = Double(tiltX) / 9000.0, ty = Double(tiltY) / 9000.0   // CG tablet tilt is -1…1

        let type: CGEventType
        if contact && !penContact { type = .leftMouseDown }
        else if !contact && penContact { type = .leftMouseUp }
        else { type = contact ? .leftMouseDragged : .mouseMoved }
        if let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left) {
            ev.setIntegerValueField(.mouseEventSubtype, value: mouseSubtypeTabletPoint)
            ev.setIntegerValueField(.tabletEventDeviceID, value: tabletDeviceID)
            ev.setDoubleValueField(.tabletEventPointPressure, value: pr)
            ev.setDoubleValueField(.mouseEventPressure, value: pr)
            ev.setDoubleValueField(.tabletEventTiltX, value: tx)
            ev.setDoubleValueField(.tabletEventTiltY, value: ty)
            if type == .leftMouseDown || type == .leftMouseUp {
                ev.setIntegerValueField(.mouseEventClickState, value: 1)
            }
            ev.post(tap: .cghidEventTap)
        }
        penContact = contact
        if barrel != penBarrel {
            post(barrel ? .rightMouseDown : .rightMouseUp, at: p, button: .right, clickCount: 1)
            penBarrel = barrel
        }
    }

    /// Release anything still held (connection dropped mid-drag), so no button stays stuck down.
    func releaseAll() {
        guard enabled, postTrusted else { return }
        let p = CGEvent(source: nil)?.location ?? .zero
        for b in buttons {
            let (cg, _, up, _) = InputInjector.types(for: b)
            post(up, at: p, button: cg, clickCount: 1)
        }
        buttons.removeAll()
        if penContact { post(.leftMouseUp, at: p, button: .left, clickCount: 1); penContact = false }
        if penBarrel { post(.rightMouseUp, at: p, button: .right, clickCount: 1); penBarrel = false }
    }

    private static func types(for button: UInt8) -> (CGMouseButton, CGEventType, CGEventType, CGEventType) {
        switch button {
        case 1: return (.right, .rightMouseDown, .rightMouseUp, .rightMouseDragged)
        case 2: return (.center, .otherMouseDown, .otherMouseUp, .otherMouseDragged)
        default: return (.left, .leftMouseDown, .leftMouseUp, .leftMouseDragged)
        }
    }

    private func post(_ type: CGEventType, at p: CGPoint, button: CGMouseButton, clickCount: Int) {
        guard let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p,
                               mouseButton: button) else { return }
        if clickCount > 0 { ev.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount)) }
        ev.post(tap: .cghidEventTap)
    }

    private func noteUntrusted(_ description: String) {
        log("  [inject] not posted (Accessibility not granted): \(description)")
    }
}
