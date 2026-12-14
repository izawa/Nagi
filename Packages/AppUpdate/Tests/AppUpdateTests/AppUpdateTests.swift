import CryptoKit
import Foundation
import Testing
@testable import AppUpdate

@Suite struct AppUpdateTests {
    let updater = AppUpdate(.init(repository: "izawa/Nagi", bundleIdentifier: "org.izawa.Nagi", name: "Nagi"))
    let team = "FJYY683YHH"

    @Test func versions() {
        typealias V = AppUpdate.Version
        #expect(V("0.10.0")! > V("0.9.12")!)
        #expect(V("v1.2.0")! == V("1.2.0")!)
        #expect(V("1.0.0")! > V("0.99.99")!)
        for bad in ["1.2", "1.2.0.1", "1.2.0-beta", "", "a.b.c", "0..1", "٠.1.0"] { #expect(V(bad) == nil, "\(bad)") }
    }

    @Test func productNames() {
        let p = updater.product
        #expect(p.dmgName(.init("1.2.0")!) == "Nagi-1.2.0.dmg")
        #expect(p.appFileName == "Nagi.app")
        #expect(p.stagingPrefix == ".Nagi-update-")
        #expect(p.latestURL.absoluteString == "https://api.github.com/repos/izawa/Nagi/releases/latest")
    }

    private func json(tag: String = "v1.2.0", name: String? = nil, digest: String? = "sha256:" + String(repeating: "ab", count: 32),
                      url: String? = nil) -> Data {
        let asset = name ?? "Nagi-1.2.0.dmg"
        var a: [String: Any] = ["name": asset, "size": 123,
                                "browser_download_url": url ?? "https://github.com/izawa/Nagi/releases/download/\(tag)/\(asset)"]
        if let digest { a["digest"] = digest }
        return try! JSONSerialization.data(withJSONObject: ["tag_name": tag, "body": "## What's new\n- x",
                                                            "published_at": "2026-12-10T01:02:03Z", "assets": [a]])
    }

    @Test func releaseFromGitHub() throws {
        let r = try updater.release(fromJSON: json())
        #expect(r.version.description == "1.2.0")
        #expect(r.dmg.size == 123)
        #expect(r.dmg.sha256 == String(repeating: "ab", count: 32))
        #expect(r.page.absoluteString == "https://github.com/izawa/Nagi/releases/tag/v1.2.0")
        #expect(r.published != nil)
        // No DMG of that version, no digest, a foreign host, a bad tag: not installable.
        #expect(throws: AppUpdate.Failure.self) { try updater.release(fromJSON: json(name: "Nagi-1.1.0.dmg")) }
        #expect(throws: AppUpdate.Failure.self) { try updater.release(fromJSON: json(digest: nil)) }
        #expect(throws: AppUpdate.Failure.self) { try updater.release(fromJSON: json(digest: "sha256:xyz")) }
        #expect(throws: AppUpdate.Failure.self) { try updater.release(fromJSON: json(url: "https://example.com/Nagi-1.2.0.dmg")) }
        #expect(throws: AppUpdate.Failure.self) { try updater.release(fromJSON: json(url: "http://github.com/x.dmg")) }
        #expect(throws: AppUpdate.Failure.self) { try updater.release(fromJSON: json(tag: "nightly")) }
        #expect(throws: AppUpdate.Failure.self) { try updater.release(fromJSON: Data("{}".utf8)) }
        // A local DMG only for a test feed.
        #expect(throws: AppUpdate.Failure.self) { try updater.release(fromJSON: json(url: "file:///tmp/Nagi-1.2.0.dmg")) }
        #expect(try updater.release(fromJSON: json(url: "file:///tmp/Nagi-1.2.0.dmg"), allowFiles: true).dmg.url.isFileURL)
    }

    @Test func downloadIsCheckedBySizeAndDigest() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "upd-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        let data = Data("dmg bytes".utf8)
        try data.write(to: file)
        let hex = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let url = URL(string: "https://github.com/x")!
        try AppUpdate.verifyDownload(file, against: .init(url: url, size: Int64(data.count), sha256: hex))
        #expect(throws: AppUpdate.Failure.self) {
            try AppUpdate.verifyDownload(file, against: .init(url: url, size: Int64(data.count) + 1, sha256: hex))
        }
        #expect(throws: AppUpdate.Failure.self) {
            try AppUpdate.verifyDownload(file, against: .init(url: url, size: Int64(data.count), sha256: String(repeating: "0", count: 64)))
        }
    }

    @Test func onlyApplicationsCopiesUpdateThemselves() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "upd-home-\(UUID().uuidString)")
        let apps = home.appending(path: "Applications")
        try FileManager.default.createDirectory(at: apps.appending(path: "Nagi.app"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appending(path: "build/Nagi.app"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(AppUpdate.installBlocker(bundle: apps.appending(path: "Nagi.app"), home: home) == nil)
        #expect(AppUpdate.installBlocker(bundle: home.appending(path: "build/Nagi.app"), home: home) == .notInApplications)
        #expect(AppUpdate.installBlocker(bundle: URL(filePath: "/private/var/folders/x/AppTranslocation/y/d/Nagi.app"), home: home) == .notInApplications)
    }

    @Test func stagedCopyIsSwappedInAndLeftoversGo() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "upd-swap-\(UUID().uuidString)")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: dir) }
        let installed = dir.appending(path: "Nagi.app")
        let new = dir.appending(path: "new/Nagi.app")
        for (app, mark) in [(installed, "old"), (new, "new")] {
            try fm.createDirectory(at: app.appending(path: "Contents"), withIntermediateDirectories: true)
            try Data(mark.utf8).write(to: app.appending(path: "Contents/mark"))
        }
        let staged = try updater.stage(new, beside: installed)
        #expect(staged.lastPathComponent.hasPrefix(updater.product.stagingPrefix))
        #expect(updater.isStaged(staged, beside: installed))
        #expect(!updater.isStaged(new, beside: installed))
        #expect(!updater.isStaged(installed, beside: installed))
        try AppUpdate.swap(staged, with: installed)
        #expect(try String(contentsOf: installed.appending(path: "Contents/mark"), encoding: .utf8) == "new")
        #expect(try String(contentsOf: staged.appending(path: "Contents/mark"), encoding: .utf8) == "old")
        updater.removeStaged(beside: installed, remove: Self.delete)
        #expect(fm.fileExists(atPath: staged.path))  // this process's copy stays while it runs
        updater.removeStaged(beside: installed, isAlive: { _ in false }, remove: Self.delete)
        #expect(!fm.fileExists(atPath: staged.path))
        #expect(fm.fileExists(atPath: installed.path))
    }

    /// The published 1.1.0 DMG, if one with its notarization ticket is in a checkout's build/
    /// (release.sh keeps it there; an unnotarized build of the same name is skipped).
    /// Tests delete leftovers instead of using the real Trash.
    static let delete: @Sendable (URL) -> Void = { try? FileManager.default.removeItem(at: $0) }

    static var publishedDMG: URL? {
        let here = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../../build/Nagi-1.1.0.dmg").standardizedFileURL
        let main = URL(filePath: "/Users/izawa/Dropbox/git/Nagi/build/Nagi-1.1.0.dmg")
        return [here, main].first { FileManager.default.fileExists(atPath: $0.path) && stapled($0) }
    }

    private static func stapled(_ dmg: URL) -> Bool {
        let p = Process()
        p.executableURL = URL(filePath: "/usr/bin/xcrun")
        p.arguments = ["stapler", "validate", "-q", dmg.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    @Test(.enabled(if: AppUpdateTests.publishedDMG != nil))
    func publishedDMGPassesTheChecks() throws {
        let dmg = try #require(Self.publishedDMG)
        try AppUpdate.verifyDMG(dmg, team: team)
        #expect(throws: AppUpdate.Failure.self) { try AppUpdate.verifyDMG(dmg, team: "AAAAAAAAAA") }
        let work = FileManager.default.temporaryDirectory.appending(path: "upd-dmg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { AppUpdate.cleanUp(workDir: work) }
        let point = try AppUpdate.mount(dmg, in: work)
        defer { AppUpdate.detach(point) }
        let app = try updater.appInDMG(point)
        try updater.verifyApp(app, team: team, expected: AppUpdate.Version("1.1.0")!)
        try updater.verifyInstalled(app, team: team)
        #expect(throws: AppUpdate.Failure.self) { try updater.verifyApp(app, team: team, expected: AppUpdate.Version("1.2.0")!) }
        #expect(throws: AppUpdate.Failure.self) { try updater.verifyApp(app, team: "AAAAAAAAAA", expected: AppUpdate.Version("1.1.0")!) }
        let other = AppUpdate(.init(repository: "izawa/HanaLima", bundleIdentifier: "org.izawa.HanaLima", name: "HanaLima"))
        #expect(throws: AppUpdate.Failure.self) { try other.verifyApp(app, team: team, expected: AppUpdate.Version("1.1.0")!) }
    }

    /// An ad hoc signed app with the product's identifier and the expected version is refused.
    @Test func adHocBuildIsRefused() throws {
        let fm = FileManager.default
        let app = fm.temporaryDirectory.appending(path: "upd-adhoc-\(UUID().uuidString)/Nagi.app")
        defer { try? fm.removeItem(at: app.deletingLastPathComponent()) }
        try fm.createDirectory(at: app.appending(path: "Contents/MacOS"), withIntermediateDirectories: true)
        try fm.copyItem(at: URL(filePath: "/usr/bin/true"), to: app.appending(path: "Contents/MacOS/Nagi"))
        let plist: [String: Any] = ["CFBundleIdentifier": "org.izawa.Nagi", "CFBundleExecutable": "Nagi",
                                    "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "1.1.0"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: app.appending(path: "Contents/Info.plist"))
        let sign = Process()
        sign.executableURL = URL(filePath: "/usr/bin/codesign")
        sign.arguments = ["--force", "-s", "-", "--identifier", "org.izawa.Nagi", app.path]
        try sign.run()
        sign.waitUntilExit()
        try #require(sign.terminationStatus == 0)
        #expect(throws: AppUpdate.Failure.self) { try updater.verifyApp(app, team: team, expected: AppUpdate.Version("1.1.0")!) }
        #expect(throws: AppUpdate.Failure.self) { try updater.verifyInstalled(app, team: team) }
    }

    @Test func stagedCopiesOfLiveProcessesStay() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "upd-left-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let prefix = updater.product.stagingPrefix
        let installed = dir.appending(path: "Nagi.app")
        let live = "\(prefix)111-\(UUID().uuidString).app"
        let ended = "\(prefix)222-\(UUID().uuidString).app"
        let foreign = "\(prefix)backup.app"  // not a name the updater makes: kept
        let link = "\(prefix)333-\(UUID().uuidString).app"  // a link, even with our name: kept
        for name in ["Nagi.app", live, ended, foreign] {
            try FileManager.default.createDirectory(at: dir.appending(path: name), withIntermediateDirectories: true)
        }
        try FileManager.default.createSymbolicLink(atPath: dir.appending(path: link).path, withDestinationPath: "/nonexistent")
        updater.removeStaged(beside: installed, isAlive: { $0 == 111 }, remove: Self.delete)
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(left == [live, foreign, link, "Nagi.app"].sorted())
        #expect(!updater.isStaged(dir.appending(path: link), beside: installed))
        // Download folders follow the same rule.
        let work = updater.newWorkDir(in: dir)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        updater.removeAbandonedWork(in: dir)
        #expect(FileManager.default.fileExists(atPath: work.path))  // this process's
        updater.removeAbandonedWork(in: dir, isAlive: { _ in false })
        #expect(!FileManager.default.fileExists(atPath: work.path))
    }
}

@Suite struct FeedTests {
    @Test func testFeedMustBeLocal() async {
        let updater = AppUpdate(.init(repository: "izawa/Nagi", bundleIdentifier: "org.izawa.Nagi", name: "Nagi"))
        await #expect(throws: AppUpdate.Failure.self) { try await updater.latest(feed: URL(string: "https://example.com/latest.json")!) }
    }
}
