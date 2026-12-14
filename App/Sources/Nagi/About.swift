import AppKit

/// "About Nagi": the standard panel, which reads the version and the build number from the
/// running bundle (`build-app.sh` writes the build number), with the author and the site below.
enum About {
    static let site = URL(string: "https://izawa.github.io/Nagi/")!

    @MainActor static func show() {
        // A menu-bar app is not active when its menu is used: without this the panel opens behind.
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: String(localized: "凪", bundle: .module),
            .credits: credits(),
        ])
    }

    /// The author, then the site as a link (the panel opens it in the browser).
    static func credits() -> NSAttributedString {
        let centred = NSMutableParagraphStyle()
        centred.alignment = .center
        let base: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: centred,
        ]
        let text = NSMutableAttributedString(string: String(localized: "作者: 井澤ゆきみつ (Yukimitsu IZAWA)", bundle: .module) + "\n", attributes: base)
        var link = base
        link[.link] = site
        text.append(NSAttributedString(string: site.absoluteString, attributes: link))
        return text
    }
}
