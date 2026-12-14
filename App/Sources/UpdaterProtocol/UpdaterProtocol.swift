import AppUpdate
import Foundation

/// What Nagi and its updater (the XPC service `NagiUpdater`, outside the sandbox) share
/// (DECISIONS D42). Nagi stays in the App Sandbox with no network entitlement; the updater reads
/// GitHub, checks the DMG and swaps the app, only when asked from the "Check for Updates…" window.
public enum Updater {
    /// The XPC service's bundle identifier (Contents/XPCServices/<this>.xpc).
    public static let serviceName = "org.izawa.Nagi.Updater"
    public static let product = AppUpdate.Product(repository: "izawa/Nagi", bundleIdentifier: "org.izawa.Nagi", name: "Nagi")

    public static func serviceInterface() -> NSXPCInterface { NSXPCInterface(with: UpdaterService.self) }
    public static func progressInterface() -> NSXPCInterface { NSXPCInterface(with: UpdaterProgress.self) }
}

/// The updater's side. It takes no paths: the app to replace is the one the updater is inside, and
/// the staged copy is the one it made. Payloads are JSON; an error is a message in English (the app
/// shows it under its own words).
@objc public protocol UpdaterService {
    /// Why this copy of Nagi can't be replaced in place (JSON `AppUpdate.Placement`), or nil.
    func installBlocker(reply: @escaping @Sendable (_ placement: Data?) -> Void)

    /// Removes what an earlier updater left (staged copies, download folders), then reads the
    /// latest release (JSON `AppUpdate.Release`). `feed` replaces GitHub's URL (a test).
    func latest(feed: String?, reply: @escaping @Sendable (_ release: Data?, _ error: String?) -> Void)

    /// Downloads and checks the release `latest` read on this connection (it must have `version`),
    /// and stages it beside the installed app. Progress goes to the connection's exported
    /// `UpdaterProgress`. Replies nil when the copy is ready.
    func prepare(version: String, reply: @escaping @Sendable (_ error: String?) -> Void)

    /// Stops a `prepare` under way (it then replies with an error) and removes a staged copy.
    func cancel(reply: @escaping @Sendable () -> Void)

    /// Once the quit is certain: checks the staged copy again (signature, version, the code hash
    /// checked in the DMG) and that the installed app is still the one launched (`launchedID`, its
    /// device and inode; `version` and `build`); swaps them, checks the swap took those two, arranges to
    /// open the new one once process `pid` has ended (or swaps back), and puts the old app in the
    /// Trash. Replies nil when swapped.
    func install(launchedID: [Int], version: String, build: String, pid: Int32, reply: @escaping @Sendable (_ error: String?) -> Void)
}

/// The app's side: download progress.
@objc public protocol UpdaterProgress: Sendable {
    func downloaded(_ fraction: Double)
}
