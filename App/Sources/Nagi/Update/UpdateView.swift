import AppUpdate
import SwiftUI

/// The "Check for Updates…" window (adapted from HanaLima's): one check per request, nothing in
/// the background.
struct UpdateView: View {
    let updater: UpdateController
    let close: () -> Void
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            content
            Text(L("更新を確かめるときと、ダウンロードするときだけ、GitHub と通信します。"))
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(width: 520)
        // The window follows the content's height as the phase changes (checking → found).
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var content: some View {
        switch updater.phase {
        case .idle, .checking:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(L("GitHub で公開中のバージョンを確かめています…"))
            }
            buttons { Button(L("閉じる"), action: close) }
        case .upToDate(let version):
            header(L("最新のバージョンです"), systemImage: "checkmark.circle.fill", color: .green)
            Text(String(format: L("お使いの凪 %@ は、公開中の最新のバージョンと同じです。"), version))
            buttons { Button(L("閉じる"), action: close).keyboardShortcut(.defaultAction) }
        case .localNewer(let current, let latest):
            header(L("公開中のものより新しいバージョンです"), systemImage: "hammer.circle.fill", color: .secondary)
            Text(String(format: L("お使いの凪 %1$@ は、公開中の最新のバージョン %2$@ より新しいビルドです。"), current, latest))
            buttons { Button(L("閉じる"), action: close).keyboardShortcut(.defaultAction) }
        case .failed(let reason):
            header(L("確かめられませんでした"), systemImage: "exclamationmark.triangle.fill", color: .orange)
            Text(reason).textSelection(.enabled)
            buttons {
                Button(L("閉じる"), action: close)
                Button(L("もう一度確かめる")) { updater.check() }.keyboardShortcut(.defaultAction)
            }
        case .available(let release):
            found(release)
            if let reason = updater.installBlocker {
                Label(reason, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
            }
            buttons(leading: true) {
                Button(L("リリースのページを開く")) { openURL(release.page) }
                Spacer()
                Button(L("閉じる"), action: close)
                if updater.installBlocker == nil {
                    Button(L("ダウンロード")) { updater.download(release) }.keyboardShortcut(.defaultAction)
                }
            }
        case .downloading(let release, let fraction):
            found(release)
            if fraction < 1 {
                ProgressView(value: fraction) {
                    Text(String(format: L("ダウンロードしています(%@)…"),
                                ByteCountFormatter.string(fromByteCount: release.dmg.size, countStyle: .file)))
                }
            } else {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(L("署名と公証を確かめ、新しい凪を用意しています…"))
                }
            }
            buttons { Button(L("中止")) { updater.cancel() } }
        case .ready(let release):
            found(release)
            Label(L("SHA-256、Developer ID の署名、Apple の公証を確かめました。"), systemImage: "checkmark.seal.fill")
                .foregroundStyle(.green)
            Text(L("凪を終了して新しいバージョンに入れ替え、起動し直します。古い凪はゴミ箱に移します。"))
                .font(.callout).foregroundStyle(.secondary)
            buttons(leading: true) {
                Button(L("中止")) { updater.cancel() }
                Spacer()
                Button(L("インストールして再起動")) { updater.installAndRelaunch() }.keyboardShortcut(.defaultAction)
            }
        case .installing(let release):
            found(release)
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(L("新しい凪に入れ替えています…"))
            }
        }
    }

    private func found(_ release: AppUpdate.Release) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            header(L("新しいバージョンがあります"), systemImage: "arrow.down.circle.fill", color: .accentColor)
            Text(String(format: L("お使いのバージョン %1$@ → 公開中のバージョン %2$@"),
                        UpdateController.currentVersion, release.version.description))
            ScrollView {
                Text(Self.notes(release.notes))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(10)
            }
            .frame(height: 240)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
        }
    }

    private func header(_ title: String, systemImage: String, color: Color) -> some View {
        Label(title, systemImage: systemImage).font(.headline).foregroundStyle(color)
    }

    /// Buttons on the right; a `Spacer` inside `content` puts the ones before it on the left.
    private func buttons(leading: Bool = false, @ViewBuilder _ content: () -> some View) -> some View {
        HStack {
            if !leading { Spacer() }
            content()
        }
    }

    private func L(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: .module) }

    /// GitHub's Markdown as SwiftUI renders it: inline marks, lines kept, headings in bold.
    static func notes(_ markdown: String) -> AttributedString {
        let text = markdown.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            let trimmed = line.drop { $0 == "#" }
            return trimmed.count < line.count ? "**\(trimmed.trimmingCharacters(in: .whitespaces))**" : String(line)
        }.joined(separator: "\n")
        return (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(markdown)
    }
}
