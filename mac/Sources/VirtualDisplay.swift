//
//  VirtualDisplay.swift — private CoreGraphics `CGVirtualDisplay`, reached purely
//  through the ObjC runtime (no private headers, no private framework linkage).
//
//  Ported verbatim from the verified PoC (_poc/vdisplay/PoC.swift). The hard-won
//  patterns are preserved exactly:
//    * classes via `objc_getClass` (dlsym), never a Swift `AnyClass` bitcast
//    * one exactly-prototyped @convention(c) objc_msgSend per signature
//    * the raw dispatch queue via `dispatch_queue_create` (dlsym)
//    * the display is held as a raw +1 reference ONLY (ARC ownership breaks teardown)
//

import Foundation
import CoreGraphics
import CoreMedia
import Darwin

private func sym(_ name: String) -> UnsafeMutableRawPointer? {
    dlsym(UnsafeMutableRawPointer(bitPattern: -2), name)
}

private let msgSendPtr: UnsafeMutableRawPointer = sym("objc_msgSend")!

private let objcGetClassFn: @convention(c) (UnsafePointer<CChar>) -> UnsafeMutableRawPointer? =
    unsafeBitCast(sym("objc_getClass")!, to: (@convention(c) (UnsafePointer<CChar>) -> UnsafeMutableRawPointer?).self)
private let objcLookUpClassFn: @convention(c) (UnsafePointer<CChar>) -> UnsafeMutableRawPointer? =
    unsafeBitCast(sym("objc_lookUpClass")!, to: (@convention(c) (UnsafePointer<CChar>) -> UnsafeMutableRawPointer?).self)

private typealias Imp0  = @convention(c) (UnsafeMutableRawPointer?, Selector) -> UnsafeMutableRawPointer?
private typealias ImpR1 = @convention(c) (UnsafeMutableRawPointer?, Selector, UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
private typealias ImpB1 = @convention(c) (UnsafeMutableRawPointer?, Selector, UnsafeMutableRawPointer?) -> Bool
private typealias ImpV0 = @convention(c) (UnsafeMutableRawPointer?, Selector) -> Void
private typealias ImpV1 = @convention(c) (UnsafeMutableRawPointer?, Selector, UnsafeMutableRawPointer?) -> Void
private typealias ImpVU = @convention(c) (UnsafeMutableRawPointer?, Selector, UInt32) -> Void
private typealias ImpVB = @convention(c) (UnsafeMutableRawPointer?, Selector, Bool) -> Void
private typealias ImpVD = @convention(c) (UnsafeMutableRawPointer?, Selector, Double) -> Void
private typealias ImpVS = @convention(c) (UnsafeMutableRawPointer?, Selector, CGSize) -> Void
private typealias ImpU0 = @convention(c) (UnsafeMutableRawPointer?, Selector) -> UInt32
private typealias ImpU64 = @convention(c) (UnsafeMutableRawPointer?, Selector) -> UInt64
private typealias ImpD0 = @convention(c) (UnsafeMutableRawPointer?, Selector) -> Double
private typealias ImpR3 = @convention(c) (UnsafeMutableRawPointer?, Selector, UInt32, UInt32, Double) -> UnsafeMutableRawPointer?

private enum Msg {
    static let m0: Imp0  = unsafeBitCast(msgSendPtr, to: Imp0.self)
    static let v0: ImpV0 = unsafeBitCast(msgSendPtr, to: ImpV0.self)
    static let r1: ImpR1 = unsafeBitCast(msgSendPtr, to: ImpR1.self)
    static let b1: ImpB1 = unsafeBitCast(msgSendPtr, to: ImpB1.self)
    static let v1: ImpV1 = unsafeBitCast(msgSendPtr, to: ImpV1.self)
    static let vu: ImpVU = unsafeBitCast(msgSendPtr, to: ImpVU.self)
    static let vb: ImpVB = unsafeBitCast(msgSendPtr, to: ImpVB.self)
    static let vd: ImpVD = unsafeBitCast(msgSendPtr, to: ImpVD.self)
    static let vs: ImpVS = unsafeBitCast(msgSendPtr, to: ImpVS.self)
    static let u0: ImpU0 = unsafeBitCast(msgSendPtr, to: ImpU0.self)
    static let u64: ImpU64 = unsafeBitCast(msgSendPtr, to: ImpU64.self)
    static let d0: ImpD0 = unsafeBitCast(msgSendPtr, to: ImpD0.self)
    static let r3: ImpR3 = unsafeBitCast(msgSendPtr, to: ImpR3.self)
}

private func ptr(_ object: AnyObject) -> UnsafeMutableRawPointer {
    Unmanaged.passUnretained(object).toOpaque()
}
private func ptr(_ string: String) -> UnsafeMutableRawPointer {
    Unmanaged.passUnretained(string as NSString).toOpaque()
}
private func cls(_ name: String) -> UnsafeMutableRawPointer? {
    name.withCString { cstr in
        if let c = objcGetClassFn(cstr) { return c }
        return objcLookUpClassFn(cstr)
    }
}
private func sel(_ name: String) -> Selector { NSSelectorFromString(name) }

/// Raw (non-bridged) serial dispatch queue for the private `setQueue:` setter.
private let rawSerialQueue: UnsafeMutableRawPointer = {
    typealias CreateFn = @convention(c) (UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
    let create = unsafeBitCast(sym("dispatch_queue_create")!, to: CreateFn.self)
    return create("com.androidfinder.vdisplay.queue", nil)!
}()

func activeDisplayIDs() -> [CGDirectDisplayID] {
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    var actual: UInt32 = 0
    guard CGGetActiveDisplayList(count, &ids, &actual) == .success else { return [] }
    return Array(ids.prefix(Int(actual)))
}

func onlineDisplayIDs() -> [CGDirectDisplayID] {
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    var actual: UInt32 = 0
    guard CGGetOnlineDisplayList(count, &ids, &actual) == .success else { return [] }
    return Array(ids.prefix(Int(actual)))
}

/// The termination handler block the driver calls if the system tears the display down.
private let terminationHandlerBlock: @convention(block) (UnsafeMutableRawPointer?) -> Void = { _ in
    log("  [CGVirtualDisplay terminationHandler] the system tore the virtual display down")
}
private let terminationHandlerPtr: UnsafeMutableRawPointer =
    unsafeBitCast(terminationHandlerBlock, to: UnsafeMutableRawPointer.self)

/// How big macOS draws text and windows on a tablet's display, like System Settings' "Larger Text ↔
/// More Space": a mode whose size in points is `fraction` of the stream's pixels, rendered at 2×
/// (HiDPI) and scaled to the stream by ScreenCaptureKit. The stream keeps the tablet's resolution.
enum TextSize: Int, CaseIterable {
    case p250, p200, p160, p133, p100

    static let defaultsKey = "TabletTextSize"
    /// Posted (main thread) when the choice changed, from the app or from System Settings.
    static let changed = Notification.Name("AndroidFinderTextSizeChanged")
    /// 200 %: exactly 2× (the stream's pixels are the HiDPI backing store), the sharpest.
    static let standard = TextSize.p200

    static var current: TextSize {
        (UserDefaults.standard.object(forKey: defaultsKey) as? Int).flatMap(TextSize.init(rawValue:)) ?? .standard
    }

    var fraction: Double {
        switch self {
        case .p250: return 0.4
        case .p200: return 0.5
        case .p160: return 0.625
        case .p133: return 0.75
        case .p100: return 1
        }
    }

    /// 100 % is the stream's pixels as they are (1×, what the app did before text sizes).
    var hiDPI: Bool { self != .p100 }

    var title: String {
        switch self {
        case .p250: return "Largest (250 %)"
        case .p200: return "Large, sharpest (200 %)"
        case .p160: return "Medium (160 %)"
        case .p133: return "Small (133 %)"
        case .p100: return "Smallest, most space (100 %)"
        }
    }

    /// The mode's size in points for a stream of `width`x`height` pixels.
    func points(_ width: Int, _ height: Int) -> (w: Int, h: Int) {
        (Int((Double(width) * fraction).rounded()), Int((Double(height) * fraction).rounded()))
    }

    /// Pixels behind one row of the mode (2× the points when HiDPI).
    func pixelsWide(_ width: Int, _ height: Int) -> Int { points(width, height).w * (hiDPI ? 2 : 1) }
}

final class VirtualDisplay {
    /// The only reference to the private display object: a raw +1 (never a Swift strong ref).
    private var raw: UnsafeMutableRawPointer?
    private(set) var displayID: CGDirectDisplayID = 0
    /// The stream's size in pixels; the display offers one mode per TextSize for it.
    let width: Int
    let height: Int
    let refresh: Double

    /// Global coordinates in points (they change with the text size).
    var bounds: CGRect { displayID != 0 ? CGDisplayBounds(displayID) : .zero }

    /// Main thread, after this display's mode changed (text size, from the app or System Settings).
    var onModeChange: (() -> Void)? {
        get { VirtualDisplay.liveLock.lock(); defer { VirtualDisplay.liveLock.unlock() }; return modeChangeHandler }
        set { VirtualDisplay.liveLock.lock(); modeChangeHandler = newValue; VirtualDisplay.liveLock.unlock() }
    }
    private var modeChangeHandler: (() -> Void)?

    init?(width: Int, height: Int, refresh: Double, name: String, serialNumber: UInt32 = 1) {
        self.width = width
        self.height = height
        self.refresh = refresh

        // The private API's setters take ObjC objects. `Unmanaged.passUnretained` on a Swift
        // *temporary* (e.g. the NSString bridge of a String) is a lifetime bug: ARC may release
        // the temporary before objc_msgSend runs — observed as EXC_BAD_ACCESS inside
        // `-[CGVirtualDisplayDescriptor setName:]`. Everything we hand out is therefore held in
        // `keepAlive` until this scope exits.
        let nameNS: NSString = name as NSString
        var keepAlive: [AnyObject] = [nameNS]
        defer { withExtendedLifetime(keepAlive) { } }

        guard let descCls = cls("CGVirtualDisplayDescriptor"),
              let modeCls = cls("CGVirtualDisplayMode"),
              let setCls = cls("CGVirtualDisplaySettings"),
              let vdCls = cls("CGVirtualDisplay") else {
            log("  CGVirtualDisplay* classes not present in the ObjC runtime")
            return nil
        }

        // ---- descriptor. Max pixels = the largest backing store of any text size: a HiDPI mode is
        // only usable when its 2× size fits (measured: with the max at the stream size, macOS lists
        // the larger HiDPI modes but refuses them, error 1001).
        let sizes = TextSize.allCases
        let maxWide = sizes.map { $0.pixelsWide(width, height) }.max() ?? width
        let maxHigh = sizes.map { $0.points(width, height).h * ($0.hiDPI ? 2 : 1) }.max() ?? height
        guard let descAlloc = Msg.m0(descCls, sel("alloc")),
              let descRaw = Msg.m0(descAlloc, sel("init")) else {
            log("  CGVirtualDisplayDescriptor alloc/init failed")
            return nil
        }
        let desc = Unmanaged<AnyObject>.fromOpaque(descRaw).takeRetainedValue()
        keepAlive.append(desc)
        Msg.v1(ptr(desc), sel("setName:"), ptr(nameNS))
        Msg.vu(ptr(desc), sel("setMaxPixelsWide:"), UInt32(maxWide))
        Msg.vu(ptr(desc), sel("setMaxPixelsHigh:"), UInt32(maxHigh))
        Msg.vs(ptr(desc), sel("setSizeInMillimeters:"), CGSize(width: 600, height: 375))
        Msg.v1(ptr(desc), sel("setQueue:"), rawSerialQueue)
        Msg.vu(ptr(desc), sel("setVendorID:"), 0x5344)
        Msg.vu(ptr(desc), sel("setProductID:"), 0x0001)
        Msg.vu(ptr(desc), sel("setSerialNumber:"), serialNumber)
        Msg.vu(ptr(desc), sel("setSerialNum:"), serialNumber)
        Msg.v1(ptr(desc), sel("setTerminationHandler:"), terminationHandlerPtr)

        // ---- one mode per text size, in points; with HiDPI on, macOS offers each at 1× and, where
        // the 2× backing store fits the max above, at 2×. Largest first: macOS takes the first mode as
        // the panel's native size and drops 1× modes above it (measured: listed smallest first, the
        // 1× native mode, i.e. 100 %, was missing).
        var modes: [AnyObject] = []
        for size in sizes.reversed() {
            let p = size.points(width, height)
            guard let modeAlloc = Msg.m0(modeCls, sel("alloc")),
                  let modeRaw = Msg.r3(modeAlloc, sel("initWithWidth:height:refreshRate:"),
                                       UInt32(p.w), UInt32(p.h), refresh) else {
                log("  CGVirtualDisplayMode init failed")
                return nil
            }
            modes.append(Unmanaged<AnyObject>.fromOpaque(modeRaw).takeRetainedValue())
        }
        keepAlive.append(contentsOf: modes)

        // ---- settings (mode list = what marks it as a display)
        guard let setAlloc = Msg.m0(setCls, sel("alloc")),
              let setRaw = Msg.m0(setAlloc, sel("init")) else {
            log("  CGVirtualDisplaySettings alloc/init failed")
            return nil
        }
        let settings = Unmanaged<AnyObject>.fromOpaque(setRaw).takeRetainedValue()
        keepAlive.append(settings)
        let modeArray = modes as NSArray
        keepAlive.append(modeArray)
        Msg.v1(ptr(settings), sel("setModes:"), ptr(modeArray))
        Msg.vu(ptr(settings), sel("setHiDPI:"), 1)
        Msg.vu(ptr(settings), sel("setRotation:"), 0)
        Msg.vb(ptr(settings), sel("setIsReference:"), false)

        // ---- the display itself
        guard let vdAlloc = Msg.m0(vdCls, sel("alloc")),
              let vdRaw = Msg.r1(vdAlloc, sel("initWithDescriptor:"), ptr(desc)) else {
            log("  CGVirtualDisplay alloc/initWithDescriptor: failed")
            return nil
        }
        let applied = Msg.b1(vdRaw, sel("applySettings:"), ptr(settings))
        guard applied else {
            log("  applySettings: returned false")
            Msg.v0(vdRaw, sel("release"))
            return nil
        }
        raw = vdRaw

        // ---- resolve the display ID (poll: it appears ~50 ms after applySettings:)
        let driverID = Msg.u0(vdRaw, sel("displayID"))
        let deadline = Date().addingTimeInterval(5.0)
        var found: CGDirectDisplayID = 0
        while Date() < deadline {
            if driverID != 0, activeDisplayIDs().contains(driverID) { found = driverID; break }
            usleep(10_000)
        }
        displayID = found
        guard found != 0 else {
            log("  vdisplay diag: requested=\(width)x\(height)@\(refresh)Hz but no displayID appeared")
            return
        }
        VirtualDisplay.register(self)
        // macOS remembers a per-display mode keyed by the display UUID (derived from the
        // descriptor's vendor/product/serial) and re-applies it when the display appears, so the
        // chosen text size is applied explicitly.
        let size = TextSize.current
        let ok = apply(size)
        log("  vdisplay: driver displayID=\(driverID), stream \(width)x\(height)@\(refresh)Hz, text size "
            + "\(size.title)\(ok ? "" : " could not be applied") -> \(modeDescription)")
    }

    /// "1280x800 pt (2560x1600 px) @120Hz".
    var modeDescription: String {
        guard let m = CGDisplayCopyDisplayMode(displayID) else { return "<no mode>" }
        return "\(m.width)x\(m.height) pt (\(m.pixelWidth)x\(m.pixelHeight) px) @\(Int(m.refreshRate.rounded()))Hz"
    }

    /// The text size the display is in now; nil for a mode that is not one of them.
    var textSize: TextSize? {
        guard let m = CGDisplayCopyDisplayMode(displayID) else { return nil }
        return TextSize.allCases.first {
            let p = $0.points(width, height)
            return m.width == p.w && m.height == p.h && m.pixelWidth == $0.pixelsWide(width, height)
        }
    }

    /// Switch the display to `size`. Returns true when it is in that mode afterwards.
    @discardableResult
    func apply(_ size: TextSize) -> Bool {
        guard displayID != 0 else { return false }
        if textSize == size { return true }
        let p = size.points(width, height)
        let px = size.pixelsWide(width, height)
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        let candidates = ((CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode]) ?? [])
            .filter { $0.width == p.w && $0.height == p.h && $0.pixelWidth == px && $0.isUsableForDesktopGUI() }
        guard let mode = candidates.min(by: { abs($0.refreshRate - refresh) < abs($1.refreshRate - refresh) }) else {
            log("  vdisplay: no usable \(p.w)x\(p.h) mode at \(px) px offered")
            return false
        }
        // Preferred: a display-configuration transaction (session-scoped, so a user's saved
        // arrangement preference is not overwritten).
        var config: CGDisplayConfigRef?
        if CGBeginDisplayConfiguration(&config) == .success, let config {
            if CGConfigureDisplayWithDisplayMode(config, displayID, mode, nil) == .success,
               CGCompleteDisplayConfiguration(config, .forSession) == .success {
                if textSize == size { return true }
            } else {
                CGCancelDisplayConfiguration(config)
            }
        }
        // Fallback: the direct setter.
        if CGDisplaySetDisplayMode(displayID, mode, nil) == .success {
            usleep(150_000)
        }
        return textSize == size
    }

    // MARK: every live display

    private static let liveLock = NSLock()
    private static let live = NSHashTable<VirtualDisplay>.weakObjects()

    private static func register(_ d: VirtualDisplay) {
        _ = modeWatch
        liveLock.lock(); live.add(d); liveLock.unlock()
    }

    /// Saves the user's text size and applies it to every tablet display now.
    static func setTextSize(_ size: TextSize) {
        UserDefaults.standard.set(size.rawValue, forKey: TextSize.defaultsKey)
        liveLock.lock(); let displays = live.allObjects; liveLock.unlock()
        DispatchQueue.global(qos: .userInitiated).async {
            for d in displays where !d.apply(size) { log("text size \(size.title): display \(d.displayID) refused it") }
        }
    }

    /// Display reconfiguration callbacks arrive on the main run loop of the thread that registered.
    private static let modeWatch: Void = {
        DispatchQueue.main.async {
            CGDisplayRegisterReconfigurationCallback({ id, flags, _ in
                guard flags.contains(.setModeFlag), !flags.contains(.beginConfigurationFlag) else { return }
                VirtualDisplay.liveLock.lock()
                let handler = VirtualDisplay.live.allObjects.first { $0.displayID == id }?.modeChangeHandler
                VirtualDisplay.liveLock.unlock()
                handler?()
            }, nil)
        }
    }()

    /// Drop the single +1 we own. CGVirtualDisplay has no destroy selector: `dealloc` is
    /// the teardown path, and it only fires when the count reaches 0.
    func destroy() {
        guard let r = raw else { return }
        let id = displayID
        Msg.v0(r, sel("release"))
        raw = nil
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if id == 0 || (!activeDisplayIDs().contains(id) && !onlineDisplayIDs().contains(id)) { break }
            usleep(30_000)
        }
        let gone = id == 0 || !activeDisplayIDs().contains(id)
        log("virtual display \(id) \(gone ? "torn down cleanly" : "STILL ENUMERATED after release")")
    }
}
