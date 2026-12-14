import CryptoKit
import Darwin
import Foundation
import os
import Security

/// Updating an app by hand ("Check for Updates…"), as HanaLima does: the latest release on GitHub,
/// compared with the running app; on request the DMG is downloaded and checked (size, SHA-256, the
/// DMG's Developer ID signature and notarization, the app's signature, identifier and version), and
/// the app is staged next to the installed one, then swapped in at quit. Nothing runs on its own.
///
/// The app is a `Product`; nothing here is specific to one app.
public struct AppUpdate: Sendable {
    public let product: Product

    public init(_ product: Product) {
        self.product = product
    }

    /// The app being updated.
    public struct Product: Sendable, Equatable {
        /// `owner/name` on GitHub.
        public let repository: String
        public let bundleIdentifier: String
        /// The app's file name without `.app`, and the DMG's prefix (`<name>-<version>.dmg`).
        public let name: String

        public init(repository: String, bundleIdentifier: String, name: String) {
            self.repository = repository
            self.bundleIdentifier = bundleIdentifier
            self.name = name
        }

        public var latestURL: URL { URL(string: "https://api.github.com/repos/\(repository)/releases/latest")! }
        public func dmgName(_ version: Version) -> String { "\(name)-\(version).dmg" }
        public var appFileName: String { "\(name).app" }
        /// The staged copy beside the installed app (a dot: Finder doesn't show it).
        public var stagingPrefix: String { ".\(name)-update-" }
        /// A download's folder (the DMG and its mount point).
        public var workPrefix: String { "\(name)-update-" }
        /// Sent instead of URLSession's default, which carries the app's name and build number.
        public var userAgent: String { "\(name)-update-check" }
    }

    /// A DMG larger than this isn't downloaded (Nagi's is about 5 MB).
    public static let dmgLimit: Int64 = 200 << 20

    public struct Failure: Error, LocalizedError, Equatable {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    // MARK: - Versions and releases

    /// major.minor.patch, compared numerically (0.10.0 > 0.9.12). Anything else isn't a version.
    public struct Version: Comparable, CustomStringConvertible, Sendable, Codable {
        public let parts: [Int]
        public init?(_ text: String) {
            let trimmed = text.hasPrefix("v") ? String(text.dropFirst()) : text
            let pieces = trimmed.split(separator: ".", omittingEmptySubsequences: false)
            guard pieces.count == 3 else { return nil }
            var parts: [Int] = []
            for piece in pieces {
                guard !piece.isEmpty, piece.allSatisfy(\.isASCII), piece.allSatisfy(\.isNumber), let n = Int(piece) else { return nil }
                parts.append(n)
            }
            self.parts = parts
        }
        public static func < (a: Version, b: Version) -> Bool { a.parts.lexicographicallyPrecedes(b.parts) }
        public var description: String { parts.map(String.init).joined(separator: ".") }
    }

    public struct Release: Sendable, Equatable, Codable {
        public let version: Version
        public let notes: String
        public let page: URL
        public let published: Date?
        public let dmg: Asset

        public struct Asset: Sendable, Equatable, Codable {
            public let url: URL
            public let size: Int64
            /// Lowercase hex.
            public let sha256: String
            public init(url: URL, size: Int64, sha256: String) {
                self.url = url
                self.size = size
                self.sha256 = sha256
            }
        }

        public static func == (a: Release, b: Release) -> Bool { a.version == b.version && a.dmg == b.dmg }
    }

    /// The release from GitHub's `releases/latest` JSON. The DMG must be `<name>-<version>.dmg` with
    /// a SHA-256 digest; without one the release can't be installed here. `allowFiles` also takes
    /// a local DMG (a test feed).
    public func release(fromJSON data: Data, allowFiles: Bool = false) throws -> Release {
        struct Raw: Decodable {
            let tag_name: String
            let body: String?
            let published_at: String?
            let assets: [RawAsset]
        }
        struct RawAsset: Decodable {
            let name: String
            let size: Int64
            let browser_download_url: String
            let digest: String?
        }
        let raw: Raw
        do { raw = try JSONDecoder().decode(Raw.self, from: data) } catch { throw Failure("GitHub's answer couldn't be read.") }
        guard let version = Version(raw.tag_name) else { throw Failure("The latest release has an unexpected tag: \(raw.tag_name)") }
        let name = product.dmgName(version)
        guard let asset = raw.assets.first(where: { $0.name == name }),
              let url = URL(string: asset.browser_download_url) else {
            throw Failure("The latest release has no \(name).")
        }
        guard Self.isGitHub(url) || (allowFiles && url.isFileURL), asset.size > 0, asset.size <= Self.dmgLimit else {
            throw Failure("\(name) comes from an unexpected place or has an unexpected size.")
        }
        guard let digest = asset.digest, digest.hasPrefix("sha256:") else { throw Failure("\(name) has no SHA-256 digest on GitHub.") }
        let hex = String(digest.dropFirst("sha256:".count)).lowercased()
        guard hex.count == 64, hex.allSatisfy(\.isHexDigit) else { throw Failure("\(name) has an unexpected digest.") }
        let page = URL(string: "https://github.com/\(product.repository)/releases/tag/")!.appending(path: raw.tag_name)
        return Release(version: version, notes: raw.body ?? "", page: page,
                       published: raw.published_at.flatMap { ISO8601DateFormatter().date(from: $0) },
                       dmg: .init(url: url, size: asset.size, sha256: hex))
    }

    /// GitHub's HTTPS download hosts (a DMG is redirected from github.com to
    /// objects.githubusercontent.com and the like).
    static func isGitHub(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host()?.lowercased(), url.user == nil, url.password == nil else { return false }
        return host == "github.com" || host.hasSuffix(".githubusercontent.com")
    }

    /// A session without cookies, credentials or cache, sending a fixed User-Agent (no version).
    /// The API's answer follows no redirect; a DMG follows only redirects to GitHub's hosts.
    public func session(followingGitHubRedirects: Bool) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpAdditionalHeaders = ["User-Agent": product.userAgent, "Accept": "application/vnd.github+json"]
        config.timeoutIntervalForRequest = 30
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: RedirectPolicy(followGitHub: followingGitHubRedirects), delegateQueue: nil)
    }

    /// The latest release. `feed`, a local `file://` JSON in GitHub's form, replaces GitHub for a
    /// test (it may point at a local DMG); nothing else is ever asked.
    public func latest(feed: URL? = nil) async throws -> Release {
        if let feed, !feed.isFileURL { throw Failure("A test feed must be a local file.") }
        let session = session(followingGitHubRedirects: false)
        defer { session.finishTasksAndInvalidate() }
        let data: Data
        let response: URLResponse
        do { (data, response) = try await session.data(from: feed ?? product.latestURL) } catch {
            throw Failure("GitHub couldn't be reached (\(error.localizedDescription)).")
        }
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            if http.statusCode == 403 || http.statusCode == 429 { throw Failure("GitHub's rate limit was reached. Try again later.") }
            throw Failure("GitHub answered \(http.statusCode).")
        }
        return try release(fromJSON: data, allowFiles: feed != nil)
    }

    // MARK: - The download

    /// Downloads the release's DMG to `file`, reporting the fraction done; stops if more than the
    /// published size arrives. Cancelling the task stops the download.
    public func download(_ asset: Release.Asset, to file: URL, progress report: @escaping @Sendable (Double) -> Void) async throws {
        if asset.url.isFileURL {  // a test feed's local DMG: a plain file of the published size
            let v = try? asset.url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard v?.isRegularFile == true, v?.isSymbolicLink == false, v?.fileSize.map(Int64.init) == asset.size else {
                throw Failure("The local DMG isn't a plain file of \(asset.size) bytes.")
            }
            try FileManager.default.copyItem(at: asset.url, to: file)
            return
        }
        let progress = DownloadProgress(limit: asset.size, report: report)
        let session = session(followingGitHubRedirects: true)
        defer { session.finishTasksAndInvalidate() }
        try await withTaskCancellationHandler {
            let temp: URL, response: URLResponse
            do { (temp, response) = try await session.download(from: asset.url, delegate: progress) } catch {
                if progress.exceeded { throw Failure("More than the published size (\(asset.size) bytes) arrived; the download was stopped.") }
                throw error
            }
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                try? FileManager.default.removeItem(at: temp)
                throw Failure("GitHub answered \(http.statusCode).")
            }
            try FileManager.default.moveItem(at: temp, to: file)
        } onCancel: {
            session.invalidateAndCancel()
        }
    }

    /// Checks a downloaded DMG against the release's size and SHA-256.
    public static func verifyDownload(_ file: URL, against asset: Release.Asset) throws {
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? -1
        guard size == asset.size else { throw Failure("The download has \(size) bytes, not \(asset.size).") }
        guard let handle = try? FileHandle(forReadingFrom: file) else { throw Failure("The download can't be read.") }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard hex == asset.sha256 else { throw Failure("The download's SHA-256 doesn't match the release.") }
    }

    // MARK: - Signatures

    /// A Developer ID Application signature of `team` (Apple's anchor, the Developer ID
    /// intermediate and leaf marks).
    static func developerID(team: String) -> String {
        #"anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "\#(team)""#
    }

    /// The running process's team, if it is signed with Developer ID (nil for ad hoc and local
    /// builds: those aren't updated in place).
    public static func runningTeam() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String else { return nil }
        return (try? check(code: staticCode, requirement: developerID(team: team), flags: [])) != nil ? team : nil
    }

    /// The DMG: Developer ID of `team`, notarized (its stapled ticket). Its signature covers the
    /// whole image, so the app inside is the notarized one.
    public static func verifyDMG(_ dmg: URL, team: String) throws {
        try check(dmg, requirement: developerID(team: team) + " and notarized", flags: [], what: "The DMG")
    }

    /// The app in the DMG (or staged): Developer ID of `team`, the product's identifier, every
    /// nested helper valid, the version `expected`, and a minimum macOS this Mac meets.
    public func verifyApp(_ app: URL, team: String, expected: Version) throws {
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        try Self.check(app, requirement: Self.developerID(team: team) + #" and identifier "\#(product.bundleIdentifier)""#,
                       flags: flags, what: "The new app")
        let info = NSDictionary(contentsOf: app.appending(path: "Contents/Info.plist"))
        guard info?["CFBundleIdentifier"] as? String == product.bundleIdentifier else { throw Failure("The new app isn't \(product.name).") }
        guard let text = info?["CFBundleShortVersionString"] as? String, Version(text) == expected else {
            throw Failure("The new app isn't version \(expected).")
        }
        if let minimum = info?["LSMinimumSystemVersion"] as? String {
            let numbers = minimum.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
            guard (1...3).contains(numbers.count), !numbers.contains(nil) else {
                throw Failure("The new app has an unreadable minimum macOS version (\(minimum)).")
            }
            let parts = numbers.compactMap { $0 } + [0, 0]
            let needed = OperatingSystemVersion(majorVersion: parts[0], minorVersion: parts[1], patchVersion: parts[2])
            guard ProcessInfo.processInfo.isOperatingSystemAtLeast(needed) else {
                throw Failure("The new app needs macOS \(minimum) or later.")
            }
        }
    }

    /// The installed app is the product, signed by `team` (an update replaces only that).
    public func verifyInstalled(_ app: URL, team: String) throws {
        try Self.check(app, requirement: Self.developerID(team: team) + #" and identifier "\#(product.bundleIdentifier)""#,
                       flags: [], what: "The installed app")
    }

    /// The app's code directory hash: tells the app that was checked from one changed since.
    public static func cdhash(_ app: URL) -> Data? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, [], &info) == errSecSuccess else { return nil }
        return (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data
    }

    /// A requirement for the other end of an XPC connection: Developer ID of `team`, `identifier`.
    public static func peerRequirement(team: String, identifier: String) -> String {
        developerID(team: team) + #" and identifier "\#(identifier)""#
    }

    private static func check(_ url: URL, requirement: String, flags: SecCSFlags, what: String) throws {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else {
            throw Failure("\(what) has no code signature.")
        }
        do { try check(code: code, requirement: requirement, flags: flags) } catch let error as Failure {
            throw Failure("\(what) failed the signature check: \(error.message)")
        }
    }

    private static func check(code: SecStaticCode, requirement text: String, flags: SecCSFlags) throws {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess else { throw Failure("bad requirement") }
        var error: Unmanaged<CFError>?
        let status = SecStaticCodeCheckValidityWithErrors(code, flags, requirement, &error)
        guard status == errSecSuccess else {
            let reason = error?.takeRetainedValue().localizedDescription ?? (SecCopyErrorMessageString(status, nil) as String? ?? "\(status)")
            throw Failure(reason)
        }
    }

    // MARK: - Where the update goes

    /// Why a copy can't be replaced in place.
    public enum Placement: Equatable, Sendable, Codable {
        /// Not in /Applications or ~/Applications (by its real path: a translocated copy isn't).
        case notInApplications
        /// In Applications, but the person can't write the folder or the app.
        case notWritable(folder: String)
    }

    /// Why the app at `bundle` can't be updated in place, or nil. Only a copy in /Applications or
    /// ~/Applications (the real path; not translocated) whose folder the person can write.
    public static func installBlocker(bundle: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Placement? {
        let real = bundle.resolvingSymlinksInPath().standardizedFileURL
        let parent = real.deletingLastPathComponent().path
        let allowed = ["/Applications", home.appending(path: "Applications").resolvingSymlinksInPath().standardizedFileURL.path]
        guard allowed.contains(parent), real.pathExtension == "app" else {
            return .notInApplications
        }
        guard FileManager.default.isWritableFile(atPath: parent), FileManager.default.isWritableFile(atPath: real.path) else {
            return .notWritable(folder: parent)
        }
        return nil
    }

    // MARK: - The DMG and the staged copy

    /// Mounts `dmg` read-only at a fresh folder in `workDir`; returns the mount point.
    public static func mount(_ dmg: URL, in workDir: URL) throws -> URL {
        let point = workDir.appending(path: "mount-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: point, withIntermediateDirectories: true)
        try run("/usr/sbin/diskutil", ["image", "attach", "--readOnly", "--nobrowse", "--mountPoint", point.path, dmg.path])
        return point
    }

    /// Unmounts and removes the (then empty) mount folder; rmdir never reaches into a mount.
    public static func detach(_ point: URL) {
        if (try? run("/usr/sbin/diskutil", ["eject", point.path])) == nil { _ = try? run("/usr/sbin/diskutil", ["eject", "force", point.path]) }
        rmdir(point.path)
    }

    /// The app at the top of a mounted DMG (a real folder, not a link).
    public func appInDMG(_ point: URL) throws -> URL {
        let app = point.appending(path: product.appFileName, directoryHint: .isDirectory)
        let values = try? app.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard values?.isDirectory == true, values?.isSymbolicLink != true else { throw Failure("The DMG has no \(product.appFileName).") }
        return app
    }

    /// Copies `app` next to `installed` (same volume, so the swap is one rename).
    public func stage(_ app: URL, beside installed: URL) throws -> URL {
        let staged = installed.deletingLastPathComponent()
            .appending(path: "\(product.stagingPrefix)\(getpid())-\(UUID().uuidString).app", directoryHint: .isDirectory)
        do { try Self.run("/usr/bin/ditto", [app.path, staged.path]) } catch {
            try? FileManager.default.removeItem(at: staged)
            throw Failure("The new app couldn't be copied next to the installed one (\(error.localizedDescription)).")
        }
        return staged
    }

    /// Swaps `staged` and `installed` in one rename: on success the old app is at `staged`.
    public static func swap(_ staged: URL, with installed: URL) throws {
        guard renamex_np(staged.path, installed.path, UInt32(RENAME_SWAP)) == 0 else {
            throw Failure("The app couldn't be replaced (\(String(cString: strerror(errno)))).")
        }
    }

    /// Whether `url` is a staged copy this product made beside `installed` (a name the updater
    /// makes, in the same folder, not a link).
    public func isStaged(_ url: URL, beside installed: URL) -> Bool {
        let name = url.lastPathComponent
        return url.deletingLastPathComponent().standardizedFileURL == installed.deletingLastPathComponent().standardizedFileURL
            && Self.ownedName(name, prefix: product.stagingPrefix, suffix: ".app") != nil && !Self.isLink(url)
    }

    /// Staged copies left beside `installed` by an updater that has ended (a crash, a quit without
    /// installing). The name carries the staging process's ID; a live one keeps its copy. They go
    /// to the Trash, not away: after a crash right after the swap, the name holds the old app.
    public func removeStaged(beside installed: URL, isAlive: (pid_t) -> Bool = AppUpdate.isAlive,
                             remove: (URL) -> Void = { try? FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) {
        Self.removeAbandoned(in: installed.deletingLastPathComponent(), prefix: product.stagingPrefix, suffix: ".app", isAlive: isAlive, remove: remove)
    }

    /// A fresh folder for one download (the DMG and its mount), named like a staged copy.
    public func newWorkDir(in parent: URL = FileManager.default.temporaryDirectory) -> URL {
        parent.appending(path: "\(product.workPrefix)\(getpid())-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    /// Download folders (a DMG still mounted too) left by an updater that ended mid-way.
    public func removeAbandonedWork(in parent: URL = FileManager.default.temporaryDirectory, isAlive: (pid_t) -> Bool = AppUpdate.isAlive) {
        Self.removeAbandoned(in: parent, prefix: product.workPrefix, suffix: "", isAlive: isAlive, remove: Self.cleanUp(workDir:))
    }

    public static func isAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

    /// The owner's pid if `name` is `<prefix><pid>-<UUID><suffix>`.
    private static func ownedName(_ name: String, prefix: String, suffix: String) -> pid_t? {
        guard name.hasPrefix(prefix), name.hasSuffix(suffix), name.count > prefix.count + suffix.count else { return nil }
        let core = name.dropFirst(prefix.count).dropLast(suffix.count)
        guard let dash = core.firstIndex(of: "-"), let owner = pid_t(core[..<dash]), owner > 0,
              UUID(uuidString: String(core[core.index(after: dash)...])) != nil else { return nil }
        return owner
    }

    /// Removes entries named `<prefix><pid>-<UUID><suffix>` whose process has ended (this process
    /// counts as alive); anything else with the prefix isn't ours and stays, links too.
    private static func removeAbandoned(in parent: URL, prefix: String, suffix: String, isAlive: (pid_t) -> Bool, remove: (URL) -> Void) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        for name in names {
            guard let owner = ownedName(name, prefix: prefix, suffix: suffix) else { continue }
            let url = parent.appending(path: name)
            guard !isAlive(owner), !isLink(url) else { continue }
            remove(url)
        }
    }

    private static func isLink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
    }

    /// The file's identity (device and inode): tells whether a path still names the same item.
    public static func fileID(_ url: URL) -> [Int]? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path),
              let dev = a[.systemNumber] as? Int, let ino = a[.systemFileNumber] as? Int else { return nil }
        return [dev, ino]
    }

    /// Mounts an earlier step left in `workDir` (a quit while verifying), then the folder itself.
    public static func cleanUp(workDir: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: workDir.path)) ?? []
        for name in names where name.hasPrefix("mount-") && !isLink(workDir.appending(path: name)) { detach(workDir.appending(path: name)) }
        try? FileManager.default.removeItem(at: workDir)
    }

    // MARK: - After the swap

    /// Puts the old app (now at `old`, its staging name) in the Trash under a name the Trash shows
    /// (a dot name isn't shown), or leaves it there under that name if the Trash fails.
    public func trashOld(_ old: URL, version: String) {
        let named = old.deletingLastPathComponent().appending(path: "\(product.name) (old \(version)).app")
        let target = (try? FileManager.default.moveItem(at: old, to: named)) != nil ? named : old
        try? FileManager.default.trashItem(at: target, resultingItemURL: nil)
    }

    /// Opens `app` once process `pid` has ended (a detached shell, which outlives the caller).
    /// Gives up after a minute.
    public static func relaunch(_ app: URL, after pid: pid_t) throws {
        let p = Process()
        p.executableURL = URL(filePath: "/bin/sh")
        p.arguments = ["-c", #"i=0; while kill -0 "$0" 2>/dev/null; do sleep 0.2; i=$((i+1)); [ $i -gt 300 ] && exit 0; done; exec /usr/bin/open "$1""#,
                       String(pid), app.path]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
    }

    @discardableResult
    static func run(_ tool: String, _ arguments: [String]) throws -> String {
        let p = Process()
        p.executableURL = URL(filePath: tool)
        p.arguments = arguments
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard p.terminationStatus == 0 else {
            throw Failure("\((tool as NSString).lastPathComponent) failed: \(text.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return text
    }
}

/// Follows only redirects to GitHub's hosts, and only when asked.
private final class RedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    let followGitHub: Bool
    init(followGitHub: Bool) { self.followGitHub = followGitHub }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard followGitHub, let url = request.url, AppUpdate.isGitHub(url) else { return nil }
        return request
    }
}

/// Reports a download's progress; stops it if more than the published size arrives.
private final class DownloadProgress: NSObject, URLSessionDownloadDelegate, Sendable {
    let limit: Int64
    let report: @Sendable (Double) -> Void
    private let over = OSAllocatedUnfairLock(initialState: false)
    var exceeded: Bool { over.withLock { $0 } }
    init(limit: Int64, report: @escaping @Sendable (Double) -> Void) {
        self.limit = limit
        self.report = report
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten written: Int64, totalBytesExpectedToWrite _: Int64) {
        guard written <= limit else {
            over.withLock { $0 = true }
            downloadTask.cancel()
            return
        }
        report(Double(written) / Double(limit))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}
