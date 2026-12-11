//
//  Transport.swift — reaching the tablet over USB.
//
//  The tablet app listens on TCP 1450. Over USB the engine runs `adb forward tcp:<usbPort> tcp:1450`
//  and connects to 127.0.0.1:<usbPort> (StreamHost.ensureForward); over Wi-Fi it connects to the
//  tablet directly. This file finds and runs adb without relying on the inherited environment, and
//  installs the Ctrl-C / SIGTERM handlers that let a session tear down cleanly.
//

import Foundation

enum USBForward {
    /// UserDefaults key for the explicit adb path set in the Settings window ("" = automatic).
    static let adbPathDefaultsKey = "AdbPath"

    /// The user's explicit adb path, or nil when unset/blank.
    static func configuredAdbPath() -> String? {
        let s = (UserDefaults.standard.string(forKey: adbPathDefaultsKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    private static func isExecutable(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
            return false
        }
        return FileManager.default.isExecutableFile(atPath: path)
    }

    /// Locations tried, in order, after PATH. /opt/homebrew/bin is where a Homebrew adb lives — the
    /// case that broke the launchd-launched app, because launchd hands a job only
    /// /usr/bin:/bin:/usr/sbin:/sbin. The copy the app downloads (AdbTools) is last, so an adb the
    /// user installed keeps priority.
    static func knownAdbLocations() -> [String] {
        let home = NSHomeDirectory()
        return [
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
            "\(home)/Library/Android/sdk/platform-tools/adb",
            "\(home)/Android/sdk/platform-tools/adb",
            AdbTools.managedAdbPath,
        ]
    }

    /// Resolve adb WITHOUT relying on the inherited environment. Order: an explicit Settings path first
    /// (authoritative when set, so a wrong path fails loudly instead of silently using another adb),
    /// then $PATH, then the known install locations. Returns nil plus every location tried so the
    /// failure can name them.
    static func resolveAdb() -> (path: String?, tried: [String]) {
        if let explicit = configuredAdbPath() {
            let tag = "\(explicit)  (set in Settings)"
            if isExecutable(explicit) { return (explicit, [tag]) }
            return (nil, [tag,
                          "clear the \"adb path\" field in Settings to fall back to PATH and the common locations"])
        }

        var tried: [String] = []
        let envPATH = ProcessInfo.processInfo.environment["PATH"] ?? ""
        if envPATH.isEmpty {
            tried.append("<PATH is empty>")
        } else {
            for dir in envPATH.split(separator: ":") where !dir.isEmpty {
                let p = "\(dir)/adb"
                tried.append("\(p)  (from PATH)")
                if isExecutable(p) { return (p, tried) }
            }
        }
        for p in knownAdbLocations() {
            tried.append("\(p)  (known location)")
            if isExecutable(p) { return (p, tried) }
        }
        return (nil, tried)
    }

    /// The adb that would be used, or nil.
    static func resolvedAdbPath() -> String? { resolveAdb().path }

    /// Actionable, multi-line failure text naming every location tried. Shown in the GUI and logged.
    static func missingAdbMessage() -> String {
        let (_, tried) = resolveAdb()
        var lines = ["adb was not found, so the USB transport cannot start."]
        if configuredAdbPath() != nil {
            lines.append("The \"adb path\" set in Settings is not runnable. Fix it, or clear it to search automatically.")
        } else {
            lines.append("Download it in Settings (\"Download adb…\"), set the \"adb path\" field, or install Android platform-tools.")
        }
        lines.append("locations tried:")
        lines.append(contentsOf: tried.map { "  \($0)" })
        return lines.joined(separator: "\n")
    }

    /// Run adb by its RESOLVED ABSOLUTE PATH — never via the inherited PATH, which launchd reduces.
    /// Returns (exitStatus, combinedOutput), or nil when adb cannot be found or launched.
    @discardableResult
    static func adb(_ args: [String]) -> (status: Int32, output: String)? {
        guard let path = resolvedAdbPath() else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    /// A device in state `device` (authorised and ready).
    static func readyDeviceSerial() -> String? {
        guard let r = adb(["devices"]) else { return nil }
        for line in r.output.split(separator: "\n").dropFirst() {
            let parts = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
            if parts.count >= 2, parts[1] == "device" { return String(parts[0]) }
        }
        return nil
    }
}

/// Set by the CLI entry point so a SIGTERM/SIGINT stops the engine and lets its normal teardown
/// (virtual display, adb forward) run.
var signalStopHook: (() -> Void)?
private var signalSources: [DispatchSourceSignal] = []

/// Stop cleanly on Ctrl-C / SIGTERM. The handlers run on a normal thread (not in signal context), so
/// the engine's teardown may call out to adb there. Idempotent.
private let signalCleanupOnce: Void = {
    for sig in [SIGINT, SIGTERM] {
        signal(sig, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
        src.setEventHandler {
            log("signal \(sig) received — stopping")
            if let hook = signalStopHook {
                hook()
            } else {
                exit(0)
            }
        }
        src.resume()
        signalSources.append(src)
    }
}()

func installSignalCleanup() {
    _ = signalCleanupOnce
}
