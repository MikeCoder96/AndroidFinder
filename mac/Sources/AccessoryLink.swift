//
//  AccessoryLink.swift — USB without developer mode: Android Open Accessory (AOA 2).
//
//  The Mac sends the AOA control requests to an Android device (GET_PROTOCOL, the identifying
//  strings, START); the device re-enumerates as 18d1:2d00 (2d01 with USB debugging on) with the same
//  USB serial number, Android opens the AndroidFinder app for the accessory, and the session's byte
//  stream runs over the accessory interface's two bulk pipes (PROTOCOL.md, "USB accessory").
//
//  Everything here is user space (IOUSBHost): no driver, no entitlement.
//

import Foundation
import IOKit
import IOUSBHost

/// One Android USB device as IOKit sees it.
struct AndroidUsbDevice: Equatable {
    let registryID: UInt64
    let vendorID: Int
    let productID: Int
    let serial: String
    /// "SAMSUNG SAMSUNG_Android" etc., for the approval prompt.
    let label: String

    var isAccessory: Bool { vendorID == 0x18D1 && (productID == 0x2D00 || productID == 0x2D01) }
}

enum AndroidAccessory {
    /// PROTOCOL.md: manufacturer, model, description, version, URI, serial. Android builds its
    /// permission dialog from the description ("Allow AndroidFinder to access your Mac?").
    static let strings = ["AndroidFinder", "AndroidFinder Mac", "your Mac", "1", "", "androidfinder"]

    /// USB vendor IDs of Android device makers. Only these are offered accessory mode: AOA requests to
    /// other devices (keyboards, drives) are pointless, and a phone plugged in to charge is only
    /// switched after the user allowed that device.
    static let androidVendors: Set<Int> = [
        0x04E8, 0x18D1, 0x2717, 0x2A70, 0x22B8, 0x1004, 0x12D1, 0x0FCE, 0x17EF, 0x22D9, 0x0B05, 0x0BB4,
        0x19D2, 0x2E04, 0x2B4C, 0x2D95, 0x1BBB, 0x1949, 0x2E17, 0x2AE5, 0x05C6, 0x0E8D, 0x1EBF, 0x2916,
    ]

    static func service(registryID: UInt64) -> io_service_t? {
        let s = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(registryID))
        return s == 0 ? nil : s
    }

    static func describe(_ s: io_service_t) -> AndroidUsbDevice? {
        func prop<T>(_ key: String) -> T? {
            IORegistryEntryCreateCFProperty(s, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? T
        }
        guard let vid: Int = prop("idVendor"), let pid: Int = prop("idProduct") else { return nil }
        var id: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(s, &id)
        let serial: String = prop("USB Serial Number") ?? prop("kUSBSerialNumberString") ?? ""
        let vendor: String = prop("USB Vendor Name") ?? ""
        let product: String = prop("USB Product Name") ?? ""
        return AndroidUsbDevice(registryID: id, vendorID: vid, productID: pid, serial: serial,
                                label: [vendor, product].filter { !$0.isEmpty }.joined(separator: " "))
    }

    /// Ask the device to re-enumerate as our accessory. False when it does not speak AOA.
    static func switchToAccessory(registryID: UInt64) -> Bool {
        guard let s = service(registryID: registryID) else { return false }
        defer { IOObjectRelease(s) }
        do {
            let dev = try IOUSBHostDevice(__ioService: s, options: [], queue: nil, interestHandler: nil)
            defer { dev.destroy() }
            let version = NSMutableData(length: 2)!
            try dev.__send(IOUSBDeviceRequest(bmRequestType: 0xC0, bRequest: 51, wValue: 0, wIndex: 0, wLength: 2),
                           data: version, bytesTransferred: nil, completionTimeout: 2)
            guard version.bytes.load(as: UInt16.self) >= 1 else { return false }
            for (i, str) in strings.enumerated() {
                let bytes = NSMutableData(data: Data((str + "\0").utf8))
                try dev.__send(IOUSBDeviceRequest(bmRequestType: 0x40, bRequest: 52, wValue: 0, wIndex: UInt16(i),
                                                  wLength: UInt16(bytes.length)),
                               data: bytes, bytesTransferred: nil, completionTimeout: 2)
            }
            try dev.__send(IOUSBDeviceRequest(bmRequestType: 0x40, bRequest: 53, wValue: 0, wIndex: 0, wLength: 0),
                           data: nil, bytesTransferred: nil, completionTimeout: 2)
            return true
        } catch {
            log("USB accessory: switching registry \(registryID) failed: \(error)")
            return false
        }
    }
}

// MARK: - link

/// The session byte stream over an accessory's bulk pipes (PROTOCOL.md link rules: reads in whole
/// 16 KiB transfers with a leftover buffer; no write ends on a 512-byte boundary).
final class AccessoryLink: TabletLink {
    private static let readSize = 16384
    private static let ping: [UInt8] = [0x7F, 0, 0, 0, 0]

    private let interface: IOUSBHostInterface
    private let inPipe: IOUSBHostPipe
    private let outPipe: IOUSBHostPipe
    private var pending = Data()
    private var timeout: Double = 5
    private let stateLock = NSLock()
    private var closed = false

    /// Claim the accessory interface (number 0) of the device with this USB serial.
    init(serial: String) throws {
        guard let device = Self.accessoryService(serial: serial) else { throw SocketError.connectFailed("USB \(serial)", ENODEV) }
        defer { IOObjectRelease(device) }
        var iter: io_iterator_t = 0
        IORegistryEntryCreateIterator(device, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &iter)
        defer { IOObjectRelease(iter) }
        var found: IOUSBHostInterface?
        while case let c = IOIteratorNext(iter), c != 0 {
            defer { IOObjectRelease(c) }
            guard IOObjectConformsTo(c, "IOUSBHostInterface") != 0,
                  (IORegistryEntryCreateCFProperty(c, "bInterfaceNumber" as CFString, nil, 0)?.takeRetainedValue() as? Int) == 0
            else { continue }
            found = try IOUSBHostInterface(__ioService: c, options: [], queue: nil, interestHandler: nil)
            break
        }
        guard let intf = found else { throw SocketError.connectFailed("USB \(serial)", ENOENT) }
        func pipe(_ addresses: [Int]) -> IOUSBHostPipe? {
            for a in addresses { if let p = try? intf.copyPipe(withAddress: a) { return p } }
            return nil
        }
        guard let i = pipe(Array(0x81...0x8F)), let o = pipe(Array(0x01...0x0F)) else {
            intf.destroy()
            throw SocketError.connectFailed("USB \(serial)", EIO)
        }
        interface = intf
        inPipe = i
        outPipe = o
    }

    private static func accessoryService(serial: String) -> io_service_t? {
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iter) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iter) }
        while case let s = IOIteratorNext(iter), s != 0 {
            if let d = AndroidAccessory.describe(s), d.isAccessory, d.serial == serial { return s }
            IOObjectRelease(s)
        }
        return nil
    }

    private var isClosed: Bool { stateLock.lock(); defer { stateLock.unlock() }; return closed }

    func setTimeouts(_ seconds: Double) { timeout = seconds > 0 ? seconds : 0 }

    func readExactly(_ n: Int) throws -> Data {
        while pending.count < n {
            let chunk = NSMutableData(length: Self.readSize)!
            var got = 0
            do {
                try inPipe.__sendIORequest(with: chunk, bytesTransferred: &got, completionTimeout: timeout)
            } catch {
                if isClosed { throw SocketError.closed }
                if Self.isTimeout(error) { throw SocketError.io(EAGAIN) }
                throw SocketError.eof(pending.count, n)
            }
            pending.append(chunk.bytes.assumingMemoryBound(to: UInt8.self), count: got)
        }
        let out = pending.prefix(n)
        pending.removeFirst(n)
        return Data(out)
    }

    func writeAll(_ d: Data) throws {
        if d.isEmpty { return }
        let data = NSMutableData(data: d)
        if data.length % 512 == 0 { data.append(Self.ping, length: Self.ping.count) }
        do {
            try outPipe.__sendIORequest(with: data, bytesTransferred: nil, completionTimeout: timeout)
        } catch {
            if isClosed { throw SocketError.closed }
            throw SocketError.io(Self.isTimeout(error) ? EAGAIN : EPIPE)
        }
    }

    /// IOReturn codes arrive as NSError codes, either sign-extended or not.
    private static func isTimeout(_ error: Error) -> Bool {
        let code = Int32(truncatingIfNeeded: (error as NSError).code)
        return code == kIOReturnTimeout
    }

    func shutdown() {
        stateLock.lock(); closed = true; stateLock.unlock()
        try? inPipe.__abort(with: .synchronous)
        try? outPipe.__abort(with: .synchronous)
    }

    /// USB has no FIN: tell the tablet the session is over (BYE), so it is ready for the next one at
    /// once instead of after its 5 s silence rule. Also after shutdown(): aborting cancels only the
    /// requests pending then.
    func close() {
        shutdown()
        let bye = NSMutableData(bytes: [WireMsg.bye.rawValue, 0, 0, 0, 0], length: 5)
        try? outPipe.__sendIORequest(with: bye, bytesTransferred: nil, completionTimeout: 1)
        interface.destroy()
    }
}

// MARK: - watcher

/// Android USB devices as they come and go (IOKit first-match / terminate notifications; no polling).
final class AndroidUsbWatcher: @unchecked Sendable {
    /// The current set, on the watcher queue, after every change.
    var onChange: (([AndroidUsbDevice]) -> Void)?

    private let queue = DispatchQueue(label: "androidfinder.usb-accessory-watcher")
    private var port: IONotificationPortRef?
    private var addedIter: io_iterator_t = 0
    private var removedIter: io_iterator_t = 0
    private var devices: [UInt64: AndroidUsbDevice] = [:]

    func start() {
        queue.sync {
            guard port == nil, let p = IONotificationPortCreate(kIOMainPortDefault) else { return }
            port = p
            IONotificationPortSetDispatchQueue(p, queue)
            let me = Unmanaged.passUnretained(self).toOpaque()
            IOServiceAddMatchingNotification(p, kIOFirstMatchNotification, IOServiceMatching("IOUSBHostDevice"),
                                             { ctx, iter in Unmanaged<AndroidUsbWatcher>.fromOpaque(ctx!).takeUnretainedValue().added(iter) },
                                             me, &addedIter)
            IOServiceAddMatchingNotification(p, kIOTerminatedNotification, IOServiceMatching("IOUSBHostDevice"),
                                             { ctx, iter in Unmanaged<AndroidUsbWatcher>.fromOpaque(ctx!).takeUnretainedValue().removed(iter) },
                                             me, &removedIter)
            added(addedIter)      // arm the iterators and pick up what is already attached
            removed(removedIter)
        }
    }

    func stop() {
        queue.sync {
            if addedIter != 0 { IOObjectRelease(addedIter); addedIter = 0 }
            if removedIter != 0 { IOObjectRelease(removedIter); removedIter = 0 }
            if let p = port { IONotificationPortDestroy(p); port = nil }
            devices.removeAll()
        }
    }

    private func added(_ iter: io_iterator_t) {
        var changed = false
        while case let s = IOIteratorNext(iter), s != 0 {
            defer { IOObjectRelease(s) }
            guard let d = AndroidAccessory.describe(s), !d.serial.isEmpty,
                  d.isAccessory || AndroidAccessory.androidVendors.contains(d.vendorID) else { continue }
            devices[d.registryID] = d
            changed = true
        }
        if changed { onChange?(Array(devices.values)) }
    }

    private func removed(_ iter: io_iterator_t) {
        var changed = false
        while case let s = IOIteratorNext(iter), s != 0 {
            defer { IOObjectRelease(s) }
            var id: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(s, &id)
            if devices.removeValue(forKey: id) != nil { changed = true }
        }
        if changed { onChange?(Array(devices.values)) }
    }
}
