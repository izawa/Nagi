import AppKit
import AppUpdate
import Observation
import UpdaterProtocol

/// "Check for Updates…" (SPEC 2.4, DECISIONS D42): runs only when the user asks. Nagi stays in the
/// App Sandbox with no network entitlement; the updater (the XPC service `NagiUpdater`, outside the
/// sandbox) reads GitHub, downloads and checks the DMG, stages the new app and, once the quit is
/// certain, swaps it in and opens it again.
@MainActor @Observable final class UpdateController {
    enum Phase: Equatable {
        case idle
        case checking
        case upToDate(String)
        case localNewer(current: String, latest: String)
        case available(AppUpdate.Release)
        case downloading(AppUpdate.Release, fraction: Double)
        case ready(AppUpdate.Release)
        case installing(AppUpdate.Release)
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    /// Why this copy can't replace itself (it can still check and show the release page).
    private(set) var installBlocker: String?

    /// `--debug-update-feed URL`: another feed (a `file://` one may point at a local DMG), to try
    /// an update on a test build.
    @ObservationIgnored private let feed: String?
    @ObservationIgnored private var connection: NSXPCConnection?
    /// Counts connections made, so that the end of an earlier one isn't taken for the current one's.
    @ObservationIgnored private var connectionNumber = 0
    /// The current attempt: answers for an earlier one are dropped.
    @ObservationIgnored private var attempt = UUID()
    /// The bundle this process was started from (read at launch, by `recordLaunch`): the swap
    /// replaces only that one, not a copy another installer put there meanwhile.
    @ObservationIgnored private var launchedID: [Int]?
    /// The user chose "Install and Relaunch": the swap waits for the quit to be certain.
    @ObservationIgnored private(set) var installRequested = false
    /// The answer to `applicationShouldTerminate` while the updater swaps: given exactly once.
    @ObservationIgnored private var quitAnswer: (@MainActor (Bool) -> Void)?

    init(feed: String?) {
        self.feed = feed
    }

    static var currentVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?" }
    static var currentBuild: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?" }

    /// At launch, on the local disk only: which bundle this process was started from.
    func recordLaunch() {
        launchedID = AppUpdate.fileID(Bundle.main.bundleURL)
    }

    // MARK: - The updater

    /// The updater's proxy; the connection is made on first use, and only to the updater of this
    /// app's Developer ID team.
    private func service(onError: @escaping @MainActor (String) -> Void) -> UpdaterService? {
        if connection == nil {
            guard let team = AppUpdate.runningTeam() else {
                onError(String(localized: "このビルドは Developer ID で署名されていないので、更新を確かめられません。", bundle: .module))
                return nil
            }
            let connection = NSXPCConnection(serviceName: Updater.serviceName)
            connection.setCodeSigningRequirement(AppUpdate.peerRequirement(team: team, identifier: Updater.serviceName))
            connection.remoteObjectInterface = Updater.serviceInterface()
            connection.exportedInterface = Updater.progressInterface()
            connection.exportedObject = ProgressSink { [weak self] fraction in
                Task { @MainActor in self?.downloaded(fraction) }
            }
            // These run on XPC's queue: @Sendable, so that they don't assume the main actor. Only
            // this connection's end counts, not that of one dropped earlier.
            connectionNumber += 1
            let number = connectionNumber
            let ended: @Sendable () -> Void = { [weak self] in
                Task { @MainActor in self?.lost(number) }
            }
            connection.invalidationHandler = ended
            connection.interruptionHandler = ended
            connection.resume()
            self.connection = connection
        }
        return connection?.remoteObjectProxyWithErrorHandler { @Sendable error in
            Task { @MainActor in onError(error.localizedDescription) }
        } as? UpdaterService
    }

    /// The updater ended (a crash, or the system stopped it): whatever it held is gone. If it ended
    /// after the swap, before its answer, the quit goes on: the app on disk is already the new one.
    private func lost(_ number: Int) {
        guard let connection, number == connectionNumber else { return }
        self.connection = nil
        connection.invalidate()
        if case .installing = phase, swapped {
            attempt = UUID()
            return answerQuit(true)
        }
        switch phase {
        // `.available` too: the release the updater read went with it.
        case .checking, .available, .downloading, .ready, .installing:
            attempt = UUID()
            phase = .failed(Self.reason(String(localized: "更新の仕組み(NagiUpdater)との接続が切れました。", bundle: .module), nil))
            answerQuit(false)
        default: break
        }
    }

    /// Whether the app on disk is no longer the one launched: the updater swapped it, even if its
    /// answer never came. Running on would mean running on a bundle that has changed underneath.
    private var swapped: Bool {
        guard let launchedID, let now = AppUpdate.fileID(Bundle.main.bundleURL) else { return false }
        return now != launchedID
    }

    private func answerQuit(_ go: Bool) {
        let answer = quitAnswer
        quitAnswer = nil
        answer?(go)
    }

    /// The update window closed: with nothing under way, the updater may end (a new check opens it
    /// again). A download, a staged copy or a swap keeps it.
    func windowClosed() {
        switch phase {
        case .downloading, .ready, .installing: return
        default: break
        }
        attempt = UUID()
        phase = .idle
        let connection = connection
        self.connection = nil  // first, so that its end isn't taken for a loss
        connection?.invalidate()
    }

    // MARK: - Check

    func check() {
        switch phase {
        case .checking, .downloading, .ready, .installing: return  // already under way
        default: break
        }
        let id = UUID()
        attempt = id
        phase = .checking
        let fail: @MainActor (String) -> Void = { [weak self] message in
            guard let self, self.attempt == id else { return }
            self.phase = .failed(Self.reason(String(localized: "GitHub で公開中のバージョンを確かめられませんでした。", bundle: .module), message))
        }
        guard let service = service(onError: fail) else { return }
        service.installBlocker { [weak self] data in
            let placement = data.flatMap { try? JSONDecoder().decode(AppUpdate.Placement.self, from: $0) }
            Task { @MainActor in
                guard let self, self.attempt == id else { return }
                self.installBlocker = Self.describe(placement)
            }
        }
        service.latest(feed: feed) { [weak self] data, error in
            let release = data.flatMap { try? JSONDecoder().decode(AppUpdate.Release.self, from: $0) }
            Task { @MainActor in
                guard let self, self.attempt == id else { return }
                guard let release else { return fail(error ?? "No answer.") }
                guard let current = AppUpdate.Version(Self.currentVersion) else {
                    self.phase = .failed(String(format: String(localized: "このアプリのバージョン(%@)を読めません。", bundle: .module), Self.currentVersion))
                    return
                }
                if release.version > current { self.phase = .available(release) }
                else if release.version == current { self.phase = .upToDate(Self.currentVersion) }
                else { self.phase = .localNewer(current: Self.currentVersion, latest: release.version.description) }
            }
        }
    }

    static func describe(_ placement: AppUpdate.Placement?) -> String? {
        switch placement {
        case nil: nil
        case .notInApplications:
            String(localized: "「アプリケーション」フォルダにある凪だけが、自分で入れ替えられます。", bundle: .module)
        case .notWritable(let folder):
            String(format: String(localized: "「%@」に書き込む権限がないので、自分で入れ替えられません。管理者のアカウントで入れ替えてください。", bundle: .module), folder)
        }
    }

    /// A stage's message in the user's language, with the technical detail (English) after it.
    static func reason(_ stage: String, _ detail: String?) -> String {
        detail.map { "\(stage)\n\($0)" } ?? stage
    }

    // MARK: - Download, verify, stage

    func download(_ release: AppUpdate.Release) {
        guard installBlocker == nil else { return }
        let id = UUID()
        attempt = id
        phase = .downloading(release, fraction: 0)
        let fail: @MainActor (String) -> Void = { [weak self] message in
            guard let self, self.attempt == id else { return }
            self.phase = .failed(Self.reason(String(localized: "新しい凪を用意できませんでした。", bundle: .module), message))
        }
        service(onError: fail)?.prepare(version: release.version.description) { [weak self] error in
            Task { @MainActor in
                guard let self, self.attempt == id else { return }
                if let error { fail(error) } else { self.phase = .ready(release) }
            }
        }
    }

    private func downloaded(_ fraction: Double) {
        guard case .downloading(let release, _) = phase else { return }
        phase = .downloading(release, fraction: fraction)
    }

    /// Stops a download or a check, or forgets a staged copy.
    func cancel() {
        attempt = UUID()
        switch phase {
        case .downloading(let r, _), .ready(let r): phase = .available(r)
        default: break
        }
        service(onError: { _ in })?.cancel {}
    }

    // MARK: - Install at quit

    func installAndRelaunch() {
        guard case .ready = phase else { return }
        installRequested = true
        // On the run loop's next pass, not from inside a main-queue job: while the quit waits for
        // the updater (terminateLater), the main queue must stay free for its answer.
        NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
    }

    /// From `applicationShouldTerminate`, once the user chose "Install and Relaunch": the updater
    /// swaps the app; `done(true)` lets the quit go on, `done(false)` cancels it (the window says why).
    /// Returns false, without calling `done`, when the swap can't start (then the quit is cancelled
    /// at once).
    func installAtQuit(done: @escaping @MainActor (Bool) -> Void) -> Bool {
        installRequested = false
        guard case .ready(let release) = phase else { return false }
        let id = UUID()
        attempt = id
        let fail: @MainActor (String) -> Void = { [weak self] message in
            guard let self, self.attempt == id else { return }
            self.attempt = UUID()
            if self.swapped { return self.answerQuit(true) }  // swapped, but the answer was lost
            self.phase = .failed(Self.reason(String(localized: "凪を入れ替えられませんでした。今のバージョンのまま動いています。", bundle: .module), message))
            self.answerQuit(false)
        }
        guard let launchedID else {
            fail("Nagi couldn't tell which copy it was started from.")
            return false
        }
        guard let service = service(onError: fail) else { return false }
        quitAnswer = done
        phase = .installing(release)
        service.install(launchedID: launchedID, version: Self.currentVersion, build: Self.currentBuild,
                        pid: ProcessInfo.processInfo.processIdentifier) { [weak self] error in
            Task { @MainActor in
                guard let self, self.attempt == id else { return }
                if let error { return fail(error) }
                self.attempt = UUID()
                self.answerQuit(true)
            }
        }
        return true
    }
}

/// Receives the updater's download progress.
private final class ProgressSink: NSObject, UpdaterProgress, Sendable {
    let report: @Sendable (Double) -> Void
    init(report: @escaping @Sendable (Double) -> Void) { self.report = report }
    func downloaded(_ fraction: Double) { report(fraction) }
}
