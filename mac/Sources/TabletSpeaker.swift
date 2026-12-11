//
//  SystemAudio.swift — a tablet as a sound output of the Mac (PROTOCOL.md, Sound).
//
//  While a tablet with Play sound on is connected it appears in System Settings → Sound → Output
//  (and the menu-bar sound menu) under its name. It is a public aggregate device with a stable UID
//  per tablet, so macOS remembers it as the chosen output when the tablet comes back. Whatever
//  plays to it is captured by a Core Audio process tap on that device (muted, so it does not also
//  come out of the clock device's speakers), converted to s16le stereo and sent to the tablet.
//  Needs macOS 14.2+ and the "System Audio Recording" permission (NSAudioCaptureUsageDescription).
//

import AudioToolbox
import CoreAudio
import Foundation

final class TabletSpeaker: @unchecked Sendable {
    struct Format: Equatable {
        let rate: Int
        let channels: Int
    }
    /// Called on the capture queue with ~10 ms of s16le stereo; keep it cheap (hand off and return).
    typealias Sink = (Format, Data) -> Void

    enum Failure: Error, CustomStringConvertible {
        case coreAudio(String, OSStatus)
        case unsupported
        case noClockDevice
        var description: String {
            switch self {
            case .coreAudio(let what, let s): return "\(what) failed (\(s))"
            case .unsupported: return "sound needs macOS 14.2 or later"
            case .noClockDevice: return "no built-in sound output to run on"
            }
        }
    }

    private static let uidPrefix = "com.androidfinder.mac.speaker."
    private let queue = DispatchQueue(label: "androidfinder.audio", qos: .userInteractive)
    private let sink: Sink
    private let lock = NSLock()   // close() vs. creation; never taken by the IO block
    private var speakerID = AudioObjectID(kAudioObjectUnknown)
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var captureID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var source = AudioStreamBasicDescription()   // set before the IO block starts
    private var format = Format(rate: 48000, channels: 2)
    private var scratch: [Int16] = []                    // capture queue only
    private var lastLoudNs: UInt64 = 0                   // capture queue only
    private var selected = false                         // capture queue only: the tablet is the default output
    private var selectedCheckedNs: UInt64 = 0            // capture queue only

    /// Publish the output device `name` for the tablet `id` and capture what plays to it.
    init(name: String, id: String, sink: @escaping Sink) throws {
        self.sink = sink
        guard #available(macOS 14.2, *) else { throw Failure.unsupported }
        do { try create(name: name, uid: Self.uidPrefix + id) } catch { close(); throw error }
    }

    deinit { close() }

    /// Remove the device (macOS moves the output back to another device if it was selected).
    func close() {
        lock.lock()
        defer { lock.unlock() }
        if captureID != kAudioObjectUnknown {
            if let p = procID {
                AudioDeviceStop(captureID, p)
                AudioDeviceDestroyIOProcID(captureID, p)
            }
            AudioHardwareDestroyAggregateDevice(captureID)
        }
        procID = nil
        captureID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown, #available(macOS 14.2, *) {
            AudioHardwareDestroyProcessTap(tapID)
        }
        tapID = AudioObjectID(kAudioObjectUnknown)
        if speakerID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(speakerID)
        }
        speakerID = AudioObjectID(kAudioObjectUnknown)
    }

    /// Devices of ours left behind by a crash (public aggregate devices outlive their process).
    static func removeLeftovers() {
        for d in allDevices() where (uid(of: d) ?? "").hasPrefix(uidPrefix) {
            AudioHardwareDestroyAggregateDevice(d)
        }
    }

    // MARK: setup

    @available(macOS 14.2, *)
    private func create(name: String, uid: String) throws {
        lock.lock()
        defer { lock.unlock() }
        // A stale device with this UID (crash) would make creation fail: replace it.
        for d in Self.allDevices() where Self.uid(of: d) == uid { AudioHardwareDestroyAggregateDevice(d) }

        guard let clock = Self.clockDeviceUID() else { throw Failure.noClockDevice }
        // 1. The output device the user picks: a public aggregate over a real device (its clock).
        let speaker: [String: Any] = [
            kAudioAggregateDeviceNameKey: name,
            kAudioAggregateDeviceUIDKey: uid,
            kAudioAggregateDeviceMainSubDeviceKey: clock,
            kAudioAggregateDeviceIsPrivateKey: false,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: clock]],
        ]
        var s = AudioHardwareCreateAggregateDevice(speaker as CFDictionary, &speakerID)
        guard s == noErr else { throw Failure.coreAudio("creating the sound output", s) }

        // 2. Everything played to it, muted on the clock device's speakers.
        let desc = CATapDescription(__excludingProcesses: [], andDeviceUID: uid, withStream: 0)
        desc.name = "AndroidFinder: \(name)"
        desc.uuid = UUID()
        desc.isPrivate = true
        desc.muteBehavior = .muted
        s = AudioHardwareCreateProcessTap(desc, &tapID)
        guard s == noErr else { throw Failure.coreAudio("creating the sound capture", s) }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        s = AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &source)
        guard s == noErr else { throw Failure.coreAudio("reading the capture format", s) }
        format = Format(rate: Int(source.mSampleRate.rounded()), channels: 2)

        // 3. A private device that runs the tap and delivers its buffers to the IO block.
        let capture: [String: Any] = [
            kAudioAggregateDeviceNameKey: "AndroidFinder capture",
            kAudioAggregateDeviceUIDKey: "com.androidfinder.mac.capture." + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: clock,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: clock]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        s = AudioHardwareCreateAggregateDevice(capture as CFDictionary, &captureID)
        guard s == noErr else { throw Failure.coreAudio("creating the capture device", s) }
        var proc: AudioDeviceIOProcID?
        s = AudioDeviceCreateIOProcIDWithBlock(&proc, captureID, queue) { [weak self] _, input, _, _, _ in
            self?.captured(input)
        }
        guard s == noErr, let proc else { throw Failure.coreAudio("installing the capture callback", s) }
        procID = proc
        s = AudioDeviceStart(captureID, proc)
        guard s == noErr else { throw Failure.coreAudio("starting the capture", s) }
        log("sound: \"\(name)\" is a sound output of this Mac (\(format.rate) Hz, "
            + "\(source.mChannelsPerFrame) ch, clock \(clock))")
    }

    // MARK: devices

    private static func allDevices() -> [AudioObjectID] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let sys = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(sys, &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(sys, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func uid(of d: AudioObjectID) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(d, &addr, 0, nil, &size, &uid) == noErr, let uid else { return nil }
        return uid.takeRetainedValue() as String
    }

    /// The built-in output (always there, unlike headphones or AirPods), else any real output.
    private static func clockDeviceUID() -> String? {
        func u32(_ d: AudioObjectID, _ sel: AudioObjectPropertySelector) -> UInt32? {
            var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
            var v: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            return AudioObjectGetPropertyData(d, &addr, 0, nil, &size, &v) == noErr ? v : nil
        }
        func hasOutput(_ d: AudioObjectID) -> Bool {
            var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                                  mScope: kAudioObjectPropertyScopeOutput,
                                                  mElement: kAudioObjectPropertyElementMain)
            var size: UInt32 = 0
            return AudioObjectGetPropertyDataSize(d, &addr, 0, nil, &size) == noErr && size > 0
        }
        let outputs = allDevices().filter { hasOutput($0) && u32($0, kAudioDevicePropertyTransportType) != kAudioDeviceTransportTypeAggregate }
        let builtIn = outputs.first { u32($0, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBuiltIn }
        return (builtIn ?? outputs.first).flatMap(uid(of:))
    }

    // MARK: conversion (capture queue)

    /// Float32 (interleaved or one buffer per channel) -> s16le stereo; silent buffers are skipped.
    private func captured(_ input: UnsafePointer<AudioBufferList>) {
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let first = list.first, let firstData = first.mData, first.mDataByteSize > 0,
              source.mFormatFlags & kAudioFormatFlagIsFloat != 0, source.mBitsPerChannel == 32 else { return }
        let nonInterleaved = source.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let ch = nonInterleaved ? 1 : max(1, Int(first.mNumberChannels))
        let frames = Int(first.mDataByteSize) / 4 / ch
        guard frames > 0 else { return }
        if scratch.count < frames * 2 { scratch = [Int16](repeating: 0, count: frames * 2) }
        var loud = false
        scratch.withUnsafeMutableBufferPointer { out in
            func s16(_ v: Float) -> Int16 { Int16(max(-1, min(1, v)) * 32767) }
            let l = firstData.assumingMemoryBound(to: Float.self)
            if nonInterleaved {
                let r = (list.count > 1 ? list[1].mData : nil)?.assumingMemoryBound(to: Float.self) ?? l
                for i in 0..<frames {
                    let a = s16(l[i]), b = s16(r[i])
                    out[2 * i] = a; out[2 * i + 1] = b
                    if a != 0 || b != 0 { loud = true }
                }
            } else {
                for i in 0..<frames {
                    let a = s16(l[i * ch]), b = s16(l[i * ch + (ch > 1 ? 1 : 0)])
                    out[2 * i] = a; out[2 * i + 1] = b
                    if a != 0 || b != 0 { loud = true }
                }
            }
        }
        // Silence is sent while the tablet is the selected output, and for a few seconds after the
        // last sound otherwise: a starved low-latency track on the tablet is disabled by Android's
        // mixer and takes ~130 ms to come back, which cut or delayed the start of the next sound.
        // (1.5 Mbit/s; nothing at all when another output is selected and the tablet is quiet.)
        let now = DispatchTime.now().uptimeNanoseconds
        if now &- selectedCheckedNs > 1_000_000_000 {
            selectedCheckedNs = now
            selected = Self.defaultOutput() == speakerID
        }
        if loud { lastLoudNs = now } else if !selected && now &- lastLoudNs > 3_000_000_000 { return }
        sink(format, scratch.withUnsafeBytes { Data(bytes: $0.baseAddress!, count: frames * 4) })   // s16le (arm64 is little-endian)
    }

    private static func defaultOutput() -> AudioObjectID {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var d = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &d)
        return d
    }
}
