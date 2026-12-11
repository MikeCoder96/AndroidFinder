//
//  AdbTools.swift — downloads Android SDK Platform-Tools (adb) for the user and keeps it up to date.
//
//  adb is only needed for tablets reached with USB debugging on; USB accessory mode and Wi-Fi do not
//  use it. The copy lives in ~/Library/Application Support/AndroidFinder/platform-tools, the LAST
//  place USBForward looks, so an adb the user installed (Homebrew, Android Studio) keeps priority and
//  is never touched.
//
//  Source: Google's SDK repository manifest, stable channel, macOS archive. Before it replaces
//  anything, the archive must match the manifest's size and SHA-1, and adb must carry Google's
//  Developer ID signature.
//

import CryptoKit
import Foundation
import Security

@MainActor
final class AdbTools {
    static let shared = AdbTools()
    /// Posted on the main thread whenever the state below changes.
    static let changed = Notification.Name("AndroidFinderAdbToolsChanged")

    nonisolated static let installDir: URL =
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AndroidFinder/platform-tools", isDirectory: true)
    nonisolated static let managedAdbPath: String = installDir.appendingPathComponent("adb").path
    static let termsURL = URL(string: "https://developer.android.com/studio/terms")!

    nonisolated private static let repository = URL(string: "https://dl.google.com/android/repository/repository2-3.xml")!
    /// Google LLC's Developer ID team.
    nonisolated private static let googleSigner = "anchor apple generic and certificate leaf[subject.OU] = \"EQHXZ8M8AV\""
    private static let licenseKey = "AdbLicenseAccepted"
    private static let lastCheckKey = "AdbLastUpdateCheck"
    private static let checkEvery: TimeInterval = 24 * 3600

    struct Release: Sendable {
        let version: String
        let url: URL
        let size: Int
        let sha1: String
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// Version of the downloaded copy; nil when there is none.
    private(set) var installedVersion: String?
    /// Latest stable release, from the last check.
    private(set) var latest: Release?
    /// What is running right now ("Downloading adb 37.0.3…"); nil when idle.
    private(set) var activity: String?
    private(set) var lastError: String?
    private var timer: Timer?

    private init() {
        installedVersion = FileManager.default.isExecutableFile(atPath: Self.managedAdbPath)
            ? Self.readVersion(in: Self.installDir) : nil
    }

    /// The user agreed to the Android SDK licence (asked once, before the first download).
    var licenseAccepted: Bool {
        get { UserDefaults.standard.bool(forKey: Self.licenseKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.licenseKey) }
    }

    var updateAvailable: Release? {
        guard let have = installedVersion, let l = latest, Self.isNewer(l.version, than: have) else { return nil }
        return l
    }

    /// First download, or check now and install a newer release.
    func downloadOrUpdate() {
        guard activity == nil else { return }
        Task {
            guard await run("Checking for the latest adb…", { try await self.refreshLatest() }) else { return }
            guard let r = latest, installedVersion.map({ Self.isNewer(r.version, than: $0) }) ?? true else { return }
            await run("Downloading adb \(r.version)…") { try await self.install(r) }
        }
    }

    /// Checks once a day while the app runs (only when a downloaded copy exists). A newer release is
    /// installed only while `canInstall` allows it, so a running session's adb server is not swapped out
    /// under it; otherwise it is retried every hour.
    func startAutomaticUpdates(canInstall: @escaping @MainActor () -> Bool) {
        timer?.invalidate()
        let tick: @MainActor () -> Void = { [weak self] in self?.automaticTick(canInstall) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { MainActor.assumeIsolated { tick() } }
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in MainActor.assumeIsolated { tick() } }
    }

    private func automaticTick(_ canInstall: @escaping @MainActor () -> Bool) {
        guard installedVersion != nil, activity == nil else { return }
        let due = Date().timeIntervalSince1970 - UserDefaults.standard.double(forKey: Self.lastCheckKey) >= Self.checkEvery
        guard due || updateAvailable != nil else { return }
        Task {
            if due { await run("Checking for adb updates…") { try await self.refreshLatest() } }
            guard let r = updateAvailable, canInstall() else { return }
            await run("Updating adb to \(r.version)…") { try await self.install(r) }
        }
    }

    @discardableResult
    private func run(_ what: String, _ work: @escaping @MainActor () async throws -> Void) async -> Bool {
        activity = what
        lastError = nil
        notify()
        defer { activity = nil; notify() }
        do {
            try await work()
            return true
        } catch {
            lastError = error.localizedDescription
            log("[adb] \(what) failed: \(error.localizedDescription)")
            return false
        }
    }

    private func notify() { NotificationCenter.default.post(name: Self.changed, object: nil) }

    private func refreshLatest() async throws {
        let (data, response) = try await URLSession.shared.data(from: Self.repository)
        try Self.checkHTTP(response)
        latest = try Self.parseLatest(data)
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastCheckKey)
    }

    private func install(_ r: Release) async throws {
        let (file, response) = try await URLSession.shared.download(from: r.url)
        defer { try? FileManager.default.removeItem(at: file) }
        try Self.checkHTTP(response)
        installedVersion = try await Task.detached { try Self.verifyAndInstall(archive: file, release: r) }.value
        log("[adb] installed adb \(installedVersion ?? "?") in \(Self.installDir.path)")
    }

    // MARK: blocking helpers (any thread)

    nonisolated private static func checkHTTP(_ response: URLResponse) throws {
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw Failure("dl.google.com answered HTTP \(http.statusCode)")
        }
    }

    /// The newest stable platform-tools for macOS in Google's manifest.
    nonisolated static func parseLatest(_ data: Data) throws -> Release {
        let doc = try XMLDocument(data: data)
        func text(_ node: XMLNode, _ path: String) throws -> String? {
            try node.nodes(forXPath: path).first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let stable = try text(doc, "//channel[text()='stable']/@id") ?? "channel-0"
        var best: Release?
        for pkg in try doc.nodes(forXPath: "//remotePackage[@path='platform-tools']") {
            guard try text(pkg, "channelRef/@ref") == stable,
                  let archive = try pkg.nodes(forXPath: "archives/archive[host-os='macosx']/complete").first,
                  let file = try text(archive, "url"),
                  let url = URL(string: file, relativeTo: repository)?.absoluteURL,
                  let size = try text(archive, "size").flatMap({ Int($0) }),
                  let sha1 = try text(archive, "checksum[@type='sha1']")
            else { continue }
            let version = try ["major", "minor", "micro"].map { try text(pkg, "revision/\($0)") ?? "0" }
                .joined(separator: ".")
            if best.map({ isNewer(version, than: $0.version) }) ?? true {
                best = Release(version: version, url: url, size: size, sha1: sha1.lowercased())
            }
        }
        guard let best else { throw Failure("Google's SDK list has no stable adb for macOS") }
        return best
    }

    /// Checks the archive, unpacks it next to the destination and swaps it in. Returns the version.
    nonisolated private static func verifyAndInstall(archive: URL, release r: Release) throws -> String {
        let fm = FileManager.default
        let size = (try fm.attributesOfItem(atPath: archive.path)[.size] as? NSNumber)?.intValue
        guard size == r.size, try sha1(of: archive) == r.sha1 else {
            throw Failure("the download does not match Google's checksum")
        }
        // Unpack on the same volume, so the swap is a rename and a running adb keeps its old file.
        let parent = installDir.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        try runTool("/usr/bin/ditto", ["-x", "-k", archive.path, staging.path])
        let unpacked = staging.appendingPathComponent("platform-tools", isDirectory: true)
        guard isSignedByGoogle(unpacked.appendingPathComponent("adb")) else {
            throw Failure("the downloaded adb is not signed by Google")
        }
        guard let version = readVersion(in: unpacked) else { throw Failure("the download has no version") }
        if fm.fileExists(atPath: installDir.path) {
            _ = try fm.replaceItemAt(installDir, withItemAt: unpacked)
        } else {
            try fm.moveItem(at: unpacked, to: installDir)
        }
        return version
    }

    nonisolated private static func sha1(of file: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: file)
        defer { try? h.close() }
        var hasher = Insecure.SHA1()
        while let chunk = try h.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func isSignedByGoogle(_ file: URL) -> Bool {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(file as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(googleSigner as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    nonisolated private static func runTool(_ path: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw Failure("could not unpack the download") }
    }

    /// `Pkg.Revision` from platform-tools/source.properties.
    nonisolated private static func readVersion(in dir: URL) -> String? {
        guard let props = try? String(contentsOf: dir.appendingPathComponent("source.properties"), encoding: .utf8)
        else { return nil }
        for line in props.split(separator: "\n") where line.hasPrefix("Pkg.Revision=") {
            return String(line.dropFirst("Pkg.Revision=".count)).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    nonisolated static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }
}
