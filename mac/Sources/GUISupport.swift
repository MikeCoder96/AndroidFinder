//
//  GUISupport.swift — types shared by the engine and the menu-bar UI.
//
//  No AppKit here: the engine (StreamHost.swift) uses these too; the AppKit UI lives in GUI.swift.
//

import Foundation

// MARK: - session state

/// What the menu-bar icon reflects. Driven by `StreamHost.onState` (nil in CLI mode).
enum HostState {
    case idle
    /// Service mode: no tablet app is reachable yet; the engine keeps trying.
    case waiting
    case connecting
    case streaming
    case error

    /// Short, native-feeling text. No emoji.
    var label: String {
        switch self {
        case .idle: return "Idle"
        case .waiting: return "Waiting for the tablet"
        case .connecting: return "Connecting…"
        case .streaming: return "Streaming"
        case .error: return "Error"
        }
    }

    /// An engine is running (waiting, connecting or streaming).
    var isActive: Bool { self == .waiting || self == .connecting || self == .streaming }
}

// MARK: - typed stats

/// The counters the UI needs, exposed as a typed value so nothing has to parse the `[stats]` line.
/// Every field is filled once a second from the same numbers that produce the CLI stats line.
struct StatsSnapshot {
    /// Frames sent on the wire in this session (cumulative).
    var framesSent = 0
    /// Frames sent in the last stats interval, per second.
    var sentPerSec = 0.0
    /// FrameDone arrivals per second (the tablet's render rate).
    var acksPerSec = 0.0
    /// sendToAck round trip: median and 95th percentile of the last interval, in milliseconds.
    var ackP50Ms = 0.0
    var ackP95Ms = 0.0
    /// Mean encode time of the last interval, in milliseconds.
    var encodeAvgMs = 0.0
    /// Unacknowledged frames now, and the steady-state window.
    var inFlight = 0
    var maxInFlight = 0
    /// Frames dropped at the source in the last interval (pipeline backed up).
    var droppedSource = 0
    /// Cumulative source drops over the session.
    var droppedSourceTotal = 0
    /// Encoded/declared video size.
    var streamW = 0
    var streamH = 0
    /// Declared frame rate (the rate we encode at).
    var fps = 0
    /// Bits/s actually put on the wire over the last interval, and the configured target.
    var bytesPerSec = 0.0
    var bitrateBps = 0
    /// Seconds since the session's Configure reply.
    var uptime = 0.0

    // From the tablet's HELLO / CONFIG.
    /// e.g. "SM-X900".
    var tabletName = ""
    /// "balanced" | "high" | "max".
    var quality = ""
    var decoderName = ""
    /// Mac-side encoder, e.g. "VideoToolbox HEVC (hardware)".
    var codecName = ""
    /// Tablet-side decode time (input queued -> frame rendered), last interval.
    var decodeAvgMs = 0.0

    var bitrateMbps: Double { Double(bitrateBps) / 1_000_000.0 }
    var actualMbps: Double { bytesPerSec * 8.0 / 1_000_000.0 }
}

// MARK: - log fan-out

/// A bounded, thread-safe buffer of log lines with live observers, for the log views.
///
/// `log()` already serialises calls (it holds its lock across the sink), so `append` is called in
/// true log order. Lines are buffered and flushed to observers in small batches so a burst of
/// verbose logging cannot flood the main queue with one dispatch per line.
final class LogCenter {
    static let shared = LogCenter()

    typealias Handler = (String) -> Void

    private let lock = NSLock()
    private var lines: [String] = []
    private var handlers: [Int: Handler] = [:]
    private var nextKey = 0
    private var pending: [String] = []
    private var flushScheduled = false
    private let capacity = 4000
    private let maxLineLength = 4000

    /// Called from `log()` on arbitrary threads; must be cheap and non-blocking.
    func append(_ line: String) {
        let clamped = line.count > maxLineLength ? String(line.prefix(maxLineLength)) + " …" : line
        lock.lock()
        lines.append(clamped)
        if lines.count > capacity { lines.removeFirst(lines.count - capacity) }
        pending.append(clamped)
        let schedule = !flushScheduled
        if schedule { flushScheduled = true }
        lock.unlock()
        if schedule {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in self?.flush() }
        }
    }

    private func flush() {
        lock.lock()
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        flushScheduled = false
        let observers = Array(handlers.values)
        lock.unlock()
        guard !batch.isEmpty, !observers.isEmpty else { return }
        let chunk = batch.joined(separator: "\n")
        for h in observers { h(chunk) }
    }

    /// Subscribe and get the history in one step. Lines still waiting for the next flush are NOT in
    /// the returned history (the handler delivers them), so a new view never shows a line twice.
    func subscribe(_ h: @escaping Handler) -> [String] {
        lock.lock(); defer { lock.unlock() }
        nextKey += 1
        handlers[nextKey] = h
        return Array(lines.dropLast(min(pending.count, lines.count)))
    }
}
