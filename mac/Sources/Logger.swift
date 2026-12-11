//
//  Logger.swift — minimal, thread-safe, line-buffered stdout logging.
//
//  Every line is stamped with milliseconds since process start so the loopback
//  transcript can be lined up against the mock tablet's log.
//

import Foundation

private let gLogLock = NSLock()
private let gStartNS: UInt64 = DispatchTime.now().uptimeNanoseconds

/// Optional sink for log lines, installed by the GUI so lines can be shown in a window.
///
/// `nil` (the default, and always the case for the CLI) keeps today's behaviour exactly: every line
/// is stamped and written to stdout. When set, each fully-stamped line (without the trailing newline)
/// is handed to the sink instead — stdout gets nothing.
///
/// Contract for a sink: it MUST NOT block and MUST NOT call `log()` (the sink is invoked while the
/// logger's lock is held, so blocking stalls every logging thread and re-entering deadlocks).
var logSink: ((String) -> Void)?

func elapsedStamp() -> String {
    let now = DispatchTime.now().uptimeNanoseconds
    // `now >= gStartNS` also guards the lazy-global initialisation order under -O.
    let ns = now >= gStartNS ? now - gStartNS : 0
    return String(format: "%8.3f", Double(ns) / 1_000_000.0)
}

func log(_ s: String) {
    gLogLock.lock()
    defer { gLogLock.unlock() }
    let line = "[\(elapsedStamp())] " + s
    if let sink = logSink {
        // Held under the lock on purpose: it keeps sink callbacks in true log order. The sink must be
        // non-blocking (see the contract above).
        sink(line)
        return
    }
    FileHandle.standardOutput.write((line + "\n").data(using: .utf8)!)
}

/// A log line attributed to one tablet ("[Galaxy Tab S8 Ultra] …"), for engines running side by side.
func logTagged(_ tag: String, _ s: String) {
    log("[\(tag)] " + s)
}

/// The menu-bar app's log on disk: one file per launch in ~/Library/Logs/AndroidFinder, so the lines
/// leading up to a crash survive it (a Finder-launched app's stdout goes nowhere).
enum LogFile {
    static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/AndroidFinder", isDirectory: true)
    private static let keep = 10

    /// Creates this launch's file ("AndroidFinder 2026-12-11 14.03.22.log") and deletes all but the
    /// newest `keep`. Nil when it cannot be created.
    static func open() -> FileHandle? {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let url = directory.appendingPathComponent("AndroidFinder \(stamp.string(from: Date())).log")
        guard fm.createFile(atPath: url.path, contents: nil), let handle = try? FileHandle(forWritingTo: url)
        else { return nil }
        let old = ((try? fm.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasPrefix("AndroidFinder ") && $0.hasSuffix(".log") }
            .sorted()
            .dropLast(keep)
        for name in old { try? fm.removeItem(at: directory.appendingPathComponent(name)) }
        return handle
    }
}
