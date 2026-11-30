import Foundation
import WebKit

/// What to do with a navigation the HTML preview is about to perform.
enum HTMLNavigationPolicy: Equatable {
    /// Let WebKit perform it: the shown file itself, or a frame inside the
    /// page.
    case allowInPlace
    /// Render this local document, HTML or markdown (`InPaneDocuments`), in
    /// the code-viewer pane, the way picking it in the sidebar would. The pane
    /// re-judges containment before it does (`MarkdownLinkNavigation`).
    case openInPane(URL)
    /// Hand to `NSWorkspace.open`: the user's browser or mail app.
    case openExternally(URL)
    /// Show in Finder WITHOUT opening it. A `file:` URL never gets `open`.
    case revealInFinder(URL)
    /// Drop silently.
    case cancel
}

/// What the HTML preview hands `loadFileURL(_:allowingReadAccessTo:)` for one
/// file (`HTMLPreviewConfiguration.loadTarget`).
struct HTMLPreviewLoadTarget: Equatable {
    /// The file URL to load.
    let url: URL
    /// The folder the page may load styles, scripts, images and frames from.
    let readAccessRoot: URL
}

/// The trust rules for an HTML file rendered in the code-viewer pane. See
/// `docs/specs/2026-11-30-html-file-preview-design.md`.
///
/// Unlike the markdown view, the page runs its scripts and loads files by
/// relative path, so it gets a web view of its own. Every decision here is a
/// pure function, because WebKit's delegate callbacks never fire under
/// `swift test`.
enum HTMLPreviewConfiguration {

    /// Extensions the code-viewer pane renders as a web page. Part of
    /// `InPaneDocuments`.
    static let renderableExtensions: Set<String> = ["html", "htm"]

    /// Scripts on, so the page works as it would in a browser; everything that
    /// reaches past the page off.
    ///
    /// - No script message handlers and no URL scheme handlers: nothing in
    ///   the page can call into TBD.
    /// - A non-persistent data store: cookies, local storage and caches die
    ///   with the view.
    /// - Scripts cannot open windows by themselves, and no audio or video
    ///   starts until the user clicks it.
    ///
    /// WebKit's defaults do the rest: a `file:` page cannot fetch other
    /// `file:` URLs, and each file is its own origin.
    @MainActor
    static func make() -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.websiteDataStore = .nonPersistent()
        config.mediaTypesRequiringUserActionForPlayback = .all
        return config
    }

    /// What the view loads for `file`, and the folder the page may load
    /// styles, scripts, images and frames from.
    ///
    /// Inside the worktree, judged by the rule markdown uses
    /// (`MarkdownWorktreeContainment`: symlinks resolved on both sides), the
    /// file loads by the path it was given and may read the whole worktree.
    ///
    /// Otherwise, and when the pane has no worktree, it may read only the
    /// folder that really holds it: its symlink-resolved parent. That folder,
    /// not the link's, because a symlink in the worktree that leads outside
    /// must not grant the outside page the worktree. And the file loads by
    /// its real path too: WebKit resolves `./style.css` against the URL it
    /// loaded, so a page loaded by the link's path would look for its files
    /// next to the link and be refused them.
    static func loadTarget(forFile file: URL, worktreeRoot: String) -> HTMLPreviewLoadTarget {
        if !worktreeRoot.isEmpty {
            let root = URL(fileURLWithPath: worktreeRoot, isDirectory: true)
            if MarkdownWorktreeContainment.contains(file, in: root) {
                return HTMLPreviewLoadTarget(url: file, readAccessRoot: root)
            }
        }
        let real = file.standardizedFileURL.resolvingSymlinksInPath()
        return HTMLPreviewLoadTarget(url: real, readAccessRoot: real.deletingLastPathComponent())
    }

    /// Is `url` the shown file, ignoring the query and the fragment?
    /// `shownFile` is the URL the view loaded (`HTMLPreviewLoadTarget.url`).
    static func isShownFile(_ url: URL, shownFile: URL) -> Bool {
        url.scheme?.lowercased() == "file"
            && url.standardizedFileURL.path == shownFile.standardizedFileURL.path
    }

    /// The decision for one navigation.
    ///
    /// - Parameters:
    ///   - url: Where the navigation goes.
    ///   - shownFile: The URL the view loaded for the file the pane shows
    ///     (`HTMLPreviewLoadTarget.url`), which is its real path when the
    ///     file is a symlink that leads outside the worktree.
    ///   - isMainFrame: False for a frame inside the page. A request for a new
    ///     window (`window.open`, `target="_blank"`) counts as the main frame.
    ///   - hasUserActivation: Whether a real click or key press reached the
    ///     web view within the last second (`UserActivationTracker`). A script
    ///     can call `link.click()` or set `location.href`, and WebKit then
    ///     reports a link activation, so the navigation type proves nothing.
    static func policy(
        for url: URL?,
        shownFile: URL,
        isMainFrame: Bool,
        hasUserActivation: Bool
    ) -> HTMLNavigationPolicy {
        // Frames inside the page load as they would in a browser, within the
        // read-access root and WebKit's same-origin rules.
        guard isMainFrame else { return .allowInPlace }
        guard let url else { return .cancel }

        // The page itself: the first load, reloads, `#section` links, and a
        // single-page app changing the fragment.
        if isShownFile(url, shownFile: shownFile) { return .allowInPlace }

        // Everything past here leaves the page, so it needs a real gesture.
        guard hasUserActivation else { return .cancel }

        switch url.scheme?.lowercased() {
        case "http", "https", "mailto":
            return .openExternally(url)
        case "file":
            if InPaneDocuments.contains(url) { return .openInPane(url) }
            // NEVER `NSWorkspace.open` a file: URL. `git clone` sets no
            // quarantine attribute, so a cloned repo's .app or .command would
            // launch with Gatekeeper never consulted. Reveal it instead.
            return .revealInFinder(url)
        default:
            // Allowlist, not blocklist: about:, data:, javascript:, blob:,
            // TBD's own tbd:// and any scheme an installed app claims.
            return .cancel
        }
    }

    /// Whether a failed navigation was cancelled rather than broken.
    ///
    /// A load the view cancelled (a newer load, the user's next click) fails
    /// with `NSURLErrorCancelled`, and every policy `.cancel` can fail the
    /// navigation it stopped with WebKit's "frame load interrupted by policy
    /// change" (102 in `WebKitErrorDomain`). Neither means the file cannot be
    /// rendered; showing an error for them would show one on every blocked
    /// link.
    static func isCancellation(_ error: any Error) -> Bool {
        let error = error as NSError
        switch error.domain {
        case NSURLErrorDomain:
            return error.code == NSURLErrorCancelled
        case "WebKitErrorDomain":
            return error.code == 102
        default:
            return false
        }
    }

    /// The page's scroll offset from the result of
    /// `[window.scrollX, window.scrollY]`, which WebKit hands back as an array
    /// of `NSNumber`, or nil when it is not two finite numbers.
    static func scrollPosition(from result: Any?) -> CGPoint? {
        guard let numbers = result as? [NSNumber], numbers.count == 2 else { return nil }
        let x = numbers[0].doubleValue
        let y = numbers[1].doubleValue
        guard x.isFinite, y.isFinite else { return nil }
        return CGPoint(x: x, y: y)
    }
}
