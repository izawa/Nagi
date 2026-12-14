import AppKit
import Testing
@testable import Nagi

/// The about panel's credits: the author, then the site as a link.
@MainActor struct AboutTests {
    @Test func creditsLinkTheSite() {
        let credits = About.credits()
        #expect(credits.string.contains("井澤ゆきみつ") && credits.string.contains("Yukimitsu IZAWA"))
        let range = (credits.string as NSString).range(of: About.site.absoluteString)
        #expect(range.location != NSNotFound)
        #expect(credits.attribute(.link, at: range.location, effectiveRange: nil) as? URL == About.site)
    }
}
