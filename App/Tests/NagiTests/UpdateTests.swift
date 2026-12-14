import AppUpdate
import Foundation
import Testing
import UpdaterProtocol
@testable import Nagi

/// "Check for Updates…" on the app's side (DECISIONS D42); the checks themselves are AppUpdate's.
@MainActor struct UpdateTests {
    @Test func productIsNagi() {
        #expect(Updater.product.dmgName(.init("1.2.0")!) == "Nagi-1.2.0.dmg")
        #expect(Updater.product.bundleIdentifier == "org.izawa.Nagi")
        #expect(Updater.serviceName.hasPrefix(Updater.product.bundleIdentifier + "."))
    }

    @Test func placementsAreExplained() {
        #expect(UpdateController.describe(nil) == nil)
        #expect(UpdateController.describe(.notInApplications) != nil)
        #expect(UpdateController.describe(.notWritable(folder: "/Applications"))?.contains("/Applications") == true)
    }

    @Test func reasonKeepsTheDetail() {
        #expect(UpdateController.reason("A", "B") == "A\nB")
        #expect(UpdateController.reason("A", nil) == "A")
    }

    @Test func notesShowHeadingsInBold() {
        let notes = UpdateView.notes("## 新しいこと\n- x")
        #expect(String(notes.characters).hasPrefix("新しいこと"))
        #expect(notes.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
    }

    /// Nothing is checked at launch: recording the launch reads the local disk only.
    @Test func launchOnlyRecords() {
        let updater = UpdateController(feed: nil)
        updater.recordLaunch()
        #expect(updater.phase == .idle)
    }
}
