import AppUpdate
import Foundation
import os
import UpdaterProtocol
import XPC

/// Nagi's updater (DECISIONS D42): an XPC service inside Nagi.app, outside the App Sandbox, so that
/// it can read GitHub, mount the DMG and write the Applications folder, which Nagi can't. It runs
/// only while Nagi's "Check for Updates…" window uses it, and answers only Nagi signed by its own
/// Developer ID team.

/// This service's Developer ID team: the DMG and the new app must carry it too. Nil for a local
/// build (then nothing connects).
let team = AppUpdate.runningTeam()
let updater = AppUpdate(Updater.product)
/// The app this service is inside (Nagi.app/Contents/XPCServices/<service>.xpc): the one replaced.
let installed = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

final class Service: NSObject, UpdaterService, @unchecked Sendable {
    private weak var connection: NSXPCConnection?
    private struct State {
        /// The release `latest` read: `prepare` fetches only that one, not one the app names.
        var checked: AppUpdate.Release?
        var task: Task<Void, Never>?
        var attempt = UUID()
        var staged: URL?
        var stagedVersion: AppUpdate.Version?
        var stagedHash: Data?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(connection: NSXPCConnection) {
        self.connection = connection
    }

    func installBlocker(reply: @escaping @Sendable (Data?) -> Void) {
        reply(AppUpdate.installBlocker(bundle: installed).flatMap { try? JSONEncoder().encode($0) })
    }

    func latest(feed: String?, reply: @escaping @Sendable (Data?, String?) -> Void) {
        removeLeftovers()
        let feedURL = feed.flatMap { URL(string: $0) }
        Task {
            do {
                let release = try await updater.latest(feed: feedURL)
                self.state.withLock { $0.checked = release }
                reply(try JSONEncoder().encode(release), nil)
            } catch {
                reply(nil, error.localizedDescription)
            }
        }
    }

    /// Staged copies and download folders an updater that has ended left (named with its pid).
    private func removeLeftovers() {
        updater.removeAbandonedWork()
        if AppUpdate.installBlocker(bundle: installed) == nil { updater.removeStaged(beside: installed) }
    }

    func prepare(version: String, reply: @escaping @Sendable (String?) -> Void) {
        guard let team else { return reply("This copy of the updater isn't signed with Developer ID.") }
        guard AppUpdate.installBlocker(bundle: installed) == nil else { return reply("This copy of Nagi can't be replaced in place.") }
        let id = UUID()
        // The new attempt first, so that an earlier one finishing meanwhile can't keep its copy.
        let (release, earlier, staged) = state.withLock { s in
            defer { s.attempt = id; s.task = nil; s.staged = nil; s.stagedVersion = nil; s.stagedHash = nil }
            return (s.checked, s.task, s.staged)
        }
        earlier?.cancel()
        if let staged { try? FileManager.default.removeItem(at: staged) }
        guard let release, release.version.description == version else { return reply("Check for updates again first.") }
        let progress = connection?.remoteObjectProxy as? UpdaterProgress
        let task = Task.detached { [weak self] in
            // The download's folder and mount are gone before the answer: the app may quit right after.
            let result: Result<(URL, Data), Error>
            do { result = .success(try await Self.stage(release, team: team, progress: progress)) } catch { result = .failure(error) }
            do {
                let (staged, hash) = try result.get()
                // A cancel meanwhile: this attempt's copy goes with it.
                let kept = self?.state.withLock { s -> Bool in
                    guard s.attempt == id else { return false }
                    s.staged = staged
                    s.stagedVersion = release.version
                    s.stagedHash = hash
                    return true
                } ?? false
                guard kept else {
                    try? FileManager.default.removeItem(at: staged)
                    throw CancellationError()
                }
                reply(nil)
            } catch is CancellationError {
                reply("Cancelled.")
            } catch {
                reply(error.localizedDescription)
            }
        }
        state.withLock { if $0.attempt == id { $0.task = task } }
    }

    /// Downloads and checks `release`, and stages the app beside the installed one; returns the
    /// staged copy and the code hash checked in the DMG. Its folder and mount are removed on return.
    private static func stage(_ release: AppUpdate.Release, team: String, progress: UpdaterProgress?) async throws -> (URL, Data) {
        let work = updater.newWorkDir()
        defer { AppUpdate.cleanUp(workDir: work) }
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let dmg = work.appending(path: Updater.product.dmgName(release.version))
        try await updater.download(release.dmg, to: dmg) { progress?.downloaded($0) }
        try Task.checkCancellation()
        try AppUpdate.verifyDownload(dmg, against: release.dmg)
        try AppUpdate.verifyDMG(dmg, team: team)
        try Task.checkCancellation()
        let point = try AppUpdate.mount(dmg, in: work)
        defer { AppUpdate.detach(point) }
        let app = try updater.appInDMG(point)
        try updater.verifyApp(app, team: team, expected: release.version)
        guard let hash = AppUpdate.cdhash(app) else { throw AppUpdate.Failure("The new app has no code hash.") }
        try Task.checkCancellation()
        let staged = try updater.stage(app, beside: installed)
        do {
            try updater.verifyApp(staged, team: team, expected: release.version)
            guard AppUpdate.cdhash(staged) == hash else { throw AppUpdate.Failure("The staged copy isn't the app that was checked.") }
            try Task.checkCancellation()
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
        return (staged, hash)
    }

    func cancel(reply: @escaping @Sendable () -> Void) {
        stop()
        reply()
    }

    /// Stops a `prepare` and removes a staged copy: on `cancel`, and when Nagi drops the connection
    /// (the window closed, or Nagi quit without installing).
    func stop() {
        let task = state.withLock { s -> Task<Void, Never>? in
            s.attempt = UUID()
            defer { s.task = nil }
            return s.task
        }
        task?.cancel()
        discardStaged()
    }

    private func discardStaged() {
        let staged = state.withLock { s -> URL? in
            defer { s.staged = nil; s.stagedVersion = nil; s.stagedHash = nil }
            return s.staged
        }
        if let staged { try? FileManager.default.removeItem(at: staged) }
    }

    func install(launchedID: [Int], version: String, build: String, pid: Int32, reply: @escaping @Sendable (String?) -> Void) {
        let (staged, stagedVersion, stagedHash) = state.withLock { ($0.staged, $0.stagedVersion, $0.stagedHash) }
        guard let team, let staged, let stagedVersion, let stagedHash else { return reply("No checked update is ready.") }
        do {
            // The copy may have changed since it was checked: check it again just before. And the
            // installed app must still be the one running.
            try updater.verifyApp(staged, team: team, expected: stagedVersion)
            guard AppUpdate.cdhash(staged) == stagedHash else { throw AppUpdate.Failure("The staged copy has changed since it was checked.") }
            try updater.verifyInstalled(installed, team: team)
            let onDisk = NSDictionary(contentsOf: installed.appending(path: "Contents/Info.plist"))
            guard AppUpdate.fileID(installed) == launchedID, onDisk?["CFBundleShortVersionString"] as? String == version,
                  onDisk?["CFBundleVersion"] as? String == build else {
                throw AppUpdate.Failure("The installed app has been replaced since Nagi started.")
            }
            try AppUpdate.swap(staged, with: installed)
        } catch {
            discardStaged()
            return reply(error.localizedDescription)
        }
        state.withLock { s in s.staged = nil; s.stagedVersion = nil; s.stagedHash = nil }
        // `staged` now holds the old app, unless another installer moved either one meanwhile: then
        // what is where is unknown, and both are left (off the staging name, which cleanup removes).
        let intact = { AppUpdate.fileID(staged) == launchedID && AppUpdate.cdhash(installed) == stagedHash }
        let leave = { reply("The app was moved while it was being replaced; \(installed.path) and \(self.setAside(staged).path) were left as they are.") }
        guard intact() else { return leave() }
        do {
            try AppUpdate.relaunch(installed, after: pid)
        } catch {
            // Without a relaunch, put the old app back. If even that fails, the new one stays and
            // Nagi quits without opening again.
            guard intact() else { return leave() }
            if (try? AppUpdate.swap(staged, with: installed)) != nil {
                // Only the copy this updater made is deleted.
                if AppUpdate.cdhash(staged) == stagedHash { try? FileManager.default.removeItem(at: staged) } else { _ = setAside(staged) }
                return reply(error.localizedDescription)
            }
        }
        updater.trashOld(staged, version: version)
        reply(nil)
    }

    /// Moves an item of unknown identity off its staging name, so that no later cleanup deletes it.
    private func setAside(_ item: URL) -> URL {
        let aside = item.deletingLastPathComponent()
            .appending(path: "\(Updater.product.name) (left by the update \(UUID().uuidString.prefix(8))).app")
        return (try? FileManager.default.moveItem(at: item, to: aside)) != nil ? aside : item
    }
}

final class Listener: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // Only Nagi of this team: an XPC service can be embedded and called from another bundle.
        guard let team else { return false }
        connection.setCodeSigningRequirement(AppUpdate.peerRequirement(team: team, identifier: Updater.product.bundleIdentifier))
        connection.exportedInterface = Updater.serviceInterface()
        let service = Service(connection: connection)
        connection.exportedObject = service
        connection.remoteObjectInterface = Updater.progressInterface()
        // The release read and the staged copy live in this process: it must not be ended for
        // being idle while Nagi holds the connection (Nagi drops it when the update window closes
        // with nothing under way, and when it quits).
        xpc_transaction_begin()
        connection.invalidationHandler = {
            service.stop()
            xpc_transaction_end()
        }
        connection.resume()
        return true
    }
}

let delegate = Listener()
let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()
