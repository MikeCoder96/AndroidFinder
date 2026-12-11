//
//  Socket.swift — the byte stream to a tablet (TabletLink) and its TCP implementation: a blocking
//  POSIX client with exact-length reads. The USB accessory link is in AccessoryLink.swift.
//

import Foundation
import Darwin

enum SocketError: Error, CustomStringConvertible {
    case resolveFailed(String)
    case connectFailed(String, Int32)
    case eof(Int, Int)
    case io(Int32)
    case closed

    var description: String {
        switch self {
        case .resolveFailed(let s): return "resolve failed: \(s)"
        case .connectFailed(let h, let e): return "connect to \(h) failed (errno \(e): \(String(cString: strerror(e))))"
        case .eof(let got, let want): return "peer closed after \(got)/\(want) bytes"
        case .io(let e): return "socket I/O error (errno \(e): \(String(cString: strerror(e))))"
        case .closed: return "socket closed"
        }
    }
}

/// A connected byte stream to one tablet: TCP (Wi-Fi, adb forward) or a USB accessory. Reads throw
/// SocketError.io(EAGAIN) on timeout and SocketError.eof when the tablet went away.
protocol TabletLink: AnyObject {
    func readExactly(_ n: Int) throws -> Data
    func writeAll(_ d: Data) throws
    /// Bound blocking reads and writes (the 5 s silence rule).
    func setTimeouts(_ seconds: Double)
    /// Unblock a reader in another thread; the link is dead afterwards.
    func shutdown()
    func close()
}

final class TCPSocket: TabletLink {
    private(set) var fd: Int32 = -1
    private var isClosed = false

    /// `connectTimeout` > 0 bounds the TCP connect (an unreachable Wi-Fi address otherwise blocks
    /// for the kernel's ~75 s); 0 keeps a plain blocking connect.
    init(host: String, port: UInt16, connectTimeout: Double = 0) throws {
        var hints = addrinfo()
        hints.ai_flags = 0
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var res: UnsafeMutablePointer<addrinfo>?
        let gai = getaddrinfo(host, String(port), &hints, &res)
        guard gai == 0, let list = res else {
            throw SocketError.resolveFailed("getaddrinfo(\(host)) -> \(String(cString: gai_strerror(gai)))")
        }
        defer { freeaddrinfo(list) }

        var lastErr: Int32 = 0
        var node: UnsafeMutablePointer<addrinfo>? = list
        while let ni = node {
            let s = socket(ni.pointee.ai_family, ni.pointee.ai_socktype, ni.pointee.ai_protocol)
            if s >= 0 {
                // A write to a peer-closed socket must fail with EPIPE, not kill the process.
                var one: Int32 = 1
                setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                if TCPSocket.connect(s, ni.pointee.ai_addr, ni.pointee.ai_addrlen, timeout: connectTimeout) {
                    fd = s
                    setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
                    break
                }
                lastErr = errno
                Darwin.close(s)
            } else {
                lastErr = errno
            }
            node = ni.pointee.ai_next
        }
        if fd < 0 { throw SocketError.connectFailed(host, lastErr) }
    }

    private static func connect(_ s: Int32, _ addr: UnsafePointer<sockaddr>, _ len: socklen_t,
                                timeout: Double) -> Bool {
        guard timeout > 0 else { return Darwin.connect(s, addr, len) == 0 }
        let flags = fcntl(s, F_GETFL, 0)
        _ = fcntl(s, F_SETFL, flags | O_NONBLOCK)
        defer { _ = fcntl(s, F_SETFL, flags) }
        if Darwin.connect(s, addr, len) == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var pfd = pollfd(fd: s, events: Int16(POLLOUT), revents: 0)
        guard poll(&pfd, 1, Int32(timeout * 1000)) == 1 else { errno = ETIMEDOUT; return false }
        var soError: Int32 = 0
        var soLen = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(s, SOL_SOCKET, SO_ERROR, &soError, &soLen)
        if soError != 0 { errno = soError; return false }
        return true
    }

    /// Bound every blocking recv and send (0 = no limit): the engine's 5 s silence timeout.
    func setTimeouts(_ seconds: Double) {
        var tv = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - Double(Int(seconds))) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Read exactly `n` bytes, or throw.
    func readExactly(_ n: Int) throws -> Data {
        if n == 0 { return Data() }
        var buf = [UInt8](repeating: 0, count: n)
        var got = 0
        while got < n {
            let r = buf.withUnsafeMutableBytes { p -> Int in
                recv(fd, p.baseAddress!.advanced(by: got), n - got, 0)
            }
            if r == 0 { throw SocketError.eof(got, n) }
            if r < 0 {
                if errno == EINTR { continue }
                throw SocketError.io(errno)
            }
            got += r
        }
        return Data(buf)
    }

    func writeAll(_ d: Data) throws {
        if d.isEmpty { return }
        try d.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < d.count {
                let w = send(fd, base.advanced(by: sent), d.count - sent, 0)
                if w <= 0 {
                    if w < 0 && errno == EINTR { continue }
                    throw SocketError.io(errno)
                }
                sent += w
            }
        }
    }

    func shutdown() {
        if fd >= 0 { Darwin.shutdown(fd, SHUT_RDWR) }
    }

    func close() {
        if !isClosed, fd >= 0 {
            Darwin.close(fd)
            isClosed = true
        }
    }
}
