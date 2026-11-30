import AppKit
import os
import SwiftUI
import WebKit

private let logger = Logger(subsystem: "com.tbd.app", category: "html-preview")

// MARK: - RenderedHTMLView

/// An HTML file rendered as a web page, filling the pane, or "Unable to render
/// this file." when its load fails.
///
/// The failure is kept with the path and revision it happened on, so the next
/// revision or another file brings the page back, in a new web view.
struct RenderedHTMLView: View {
    let filePath: String
    let worktreePath: String
    let revision: Int
    let onOpenFile: (URL) -> Void

    /// The `loadKey` whose load failed.
    @State private var failedLoadKey: String?

    private var loadKey: String { "\(filePath)#\(revision)" }

    var body: some View {
        Group {
            if failedLoadKey == loadKey {
                Text("Unable to render this file.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(12)
            } else {
                let key = loadKey
                HTMLPreviewWebView(
                    filePath: filePath,
                    worktreePath: worktreePath,
                    revision: revision,
                    onOpenFile: onOpenFile,
                    onLoadFailed: { failedLoadKey = key }
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: - ActivationTrackingWebView

/// A `WKWebView` that records each real input event AppKit delivers to it.
///
/// AppKit routes a mouse event to the view under the pointer and a key event
/// to the first responder, so an event that reaches these overrides landed in
/// this web view. Nothing in the page can synthesize one.
final class ActivationTrackingWebView: WKWebView {
    private let userActivation: UserActivationTracker

    init(configuration: WKWebViewConfiguration, userActivation: UserActivationTracker) {
        self.userActivation = userActivation
        super.init(frame: .zero, configuration: configuration)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func mouseDown(with event: NSEvent) {
        userActivation.recordInput()
        super.mouseDown(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        userActivation.recordInput()
        super.mouseUp(with: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        userActivation.recordInput()
        super.otherMouseDown(with: event)
    }

    override func otherMouseUp(with event: NSEvent) {
        userActivation.recordInput()
        super.otherMouseUp(with: event)
    }

    override func keyDown(with event: NSEvent) {
        userActivation.recordInput()
        super.keyDown(with: event)
    }
}

// MARK: - HTMLPreviewWebView

/// The web view for a rendered HTML file. Its trust rules live in
/// `HTMLPreviewConfiguration`; this applies them.
///
/// It loads the file again only when the path changes. A new revision reloads
/// in place and puts the page back at its scroll position.
struct HTMLPreviewWebView: NSViewRepresentable {
    let filePath: String
    let worktreePath: String
    let revision: Int
    /// Where a link to another document in the worktree goes. The pane
    /// re-judges containment (`MarkdownLinkNavigation`) and owns the
    /// selection.
    let onOpenFile: (URL) -> Void
    /// Raised when a load this view started fails for a reason other than a
    /// cancellation.
    let onLoadFailed: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ActivationTrackingWebView {
        let coordinator = context.coordinator
        let webView = ActivationTrackingWebView(
            configuration: HTMLPreviewConfiguration.make(),
            userActivation: coordinator.userActivation
        )
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        // No `appearance` override: WebKit answers `prefers-color-scheme`
        // from the system appearance, and a page that sets no background
        // draws white, as it would in Safari.
        update(coordinator, webView: webView)
        return webView
    }

    func updateNSView(_ webView: ActivationTrackingWebView, context: Context) {
        update(context.coordinator, webView: webView)
    }

    private func update(_ coordinator: Coordinator, webView: WKWebView) {
        // Refreshed before the load check: an unchanged file still needs the
        // latest closures, which capture the current pane state.
        coordinator.onOpenFile = onOpenFile
        coordinator.onLoadFailed = onLoadFailed
        coordinator.show(
            filePath: filePath, worktreePath: worktreePath, revision: revision, in: webView)
    }

    /// Take whatever the container offers, as `MarkdownWebView` does: a
    /// `WKWebView` reports no intrinsic size, so the default sizing resolves
    /// it to zero and the pane renders empty. The page scrolls itself.
    func sizeThatFits(
        _ proposal: ProposedViewSize, nsView: ActivationTrackingWebView, context: Context
    ) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    /// The navigation and UI delegate.
    ///
    /// The UI delegate implements only `createWebViewWith`. Leaving out the
    /// JavaScript alert, confirm and prompt panels and the open panel is what
    /// makes `alert()`, `confirm()` and `prompt()` return at once and an
    /// `<input type="file">` open nothing. With no navigation-response method
    /// either, WebKit cancels a response it cannot show, so nothing downloads.
    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let userActivation = UserActivationTracker()

        /// Set by `makeNSView`/`updateNSView`.
        var onOpenFile: ((URL) -> Void)?
        var onLoadFailed: (() -> Void)?

        /// The web view this coordinator loads, for the script callbacks to
        /// reach without capturing it.
        private weak var webView: WKWebView?
        private var shownPath: String?
        private var shownFile: URL?
        private var readAccessRoot: URL?
        private var shownRevision: Int?
        /// The navigation the coordinator started last. Only its failure is
        /// reported: the page's own navigations are its business.
        private var ownNavigation: WKNavigation?
        /// Where to scroll once the reload in place finishes.
        private var pendingScroll: CGPoint?

        func show(filePath: String, worktreePath: String, revision: Int, in webView: WKWebView) {
            self.webView = webView
            if filePath != shownPath {
                let file = URL(fileURLWithPath: filePath, isDirectory: false)
                let root = HTMLPreviewConfiguration.readAccessRoot(
                    forFile: file, worktreeRoot: worktreePath)
                shownPath = filePath
                shownFile = file
                readAccessRoot = root
                shownRevision = revision
                pendingScroll = nil
                ownNavigation = webView.loadFileURL(file, allowingReadAccessTo: root)
            } else if revision != shownRevision {
                shownRevision = revision
                reloadKeepingScrollPosition(webView)
            }
        }

        /// Reads the page's scroll offset, then reloads. Best effort: a page
        /// whose script fails, or that reports no offset, reloads at the top.
        private func reloadKeepingScrollPosition(_ webView: WKWebView) {
            let path = shownPath
            let revision = shownRevision
            // Captures only the coordinator: a web view is not `Sendable`.
            webView.evaluateJavaScript("[window.scrollX, window.scrollY]") { [weak self] result, _ in
                // A newer path or revision has taken over since the read.
                guard let self, let loadedWebView = self.webView,
                      self.shownPath == path, self.shownRevision == revision else { return }
                self.pendingScroll = HTMLPreviewConfiguration.scrollPosition(from: result)
                self.reloadInPlace(loadedWebView)
            }
        }

        private func reloadInPlace(_ webView: WKWebView) {
            guard let shownFile, let readAccessRoot else { return }
            if let current = webView.url,
               HTMLPreviewConfiguration.isShownFile(current, shownFile: shownFile) {
                // WebKit's own `reload()`, which also refreshes the page's
                // styles and scripts. `WebviewPaneView.swift` adds a `Void`
                // `reload()` to every `WKWebView`, so name the right one.
                let webKitReload: (WKWebView) -> () -> WKNavigation? = WKWebView.reload
                ownNavigation = webKitReload(webView)()
            } else {
                // The page moved off its file (`history.pushState`): load the
                // file itself again.
                ownNavigation = webView.loadFileURL(shownFile, allowingReadAccessTo: readAccessRoot)
            }
        }

        // MARK: WKNavigationDelegate

        /// The annotation set on `decisionHandler` must match WebKit's modern
        /// declaration EXACTLY, as in `MarkdownWebView.Coordinator`. A
        /// near-match compiles but drops the `@objc` exposure behind a
        /// warning, and every page would navigate unchecked.
        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            let decision = policy(for: navigationAction)
            // No target frame: a request for a new window (`target="_blank"`).
            // The view never opens one; the URL goes through the rules and the
            // request itself is cancelled.
            if decision == .allowInPlace, navigationAction.targetFrame != nil {
                decisionHandler(.allow)
            } else {
                apply(decision)
                decisionHandler(.cancel)
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let navigation, navigation === ownNavigation,
                  let scroll = pendingScroll else { return }
            pendingScroll = nil
            webView.evaluateJavaScript(
                "window.scrollTo(\(scroll.x), \(scroll.y))", completionHandler: nil)
        }

        func webView(
            _ webView: WKWebView,
            didFailProvisionalNavigation navigation: WKNavigation!,
            withError error: any Error
        ) {
            reportFailure(of: navigation, error: error)
        }

        func webView(
            _ webView: WKWebView,
            didFail navigation: WKNavigation!,
            withError error: any Error
        ) {
            reportFailure(of: navigation, error: error)
        }

        // MARK: WKUIDelegate

        /// A script's `window.open`. The view never opens a second web view:
        /// the URL goes through the same rules as any other navigation.
        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            apply(policy(for: navigationAction))
            return nil
        }

        // MARK: Decisions

        private func policy(for navigationAction: WKNavigationAction) -> HTMLNavigationPolicy {
            guard let shownFile else { return .cancel }
            return HTMLPreviewConfiguration.policy(
                for: navigationAction.request.url,
                shownFile: shownFile,
                isMainFrame: navigationAction.targetFrame?.isMainFrame ?? true,
                hasUserActivation: userActivation.isActive
            )
        }

        /// Carries out a decision that leaves the page. `.allowInPlace` and
        /// `.cancel` do nothing here: an in-place navigation is WebKit's to
        /// perform, and a new-window request for the page itself has nowhere
        /// else to go.
        private func apply(_ decision: HTMLNavigationPolicy) {
            switch decision {
            case .allowInPlace, .cancel:
                break
            case .openInPane(let target):
                if let onOpenFile {
                    onOpenFile(target)
                } else {
                    logger.debug("no in-pane handler for \(target.path, privacy: .public)")
                }
            case .openExternally(let target):
                NSWorkspace.shared.open(target)
            case .revealInFinder(let target):
                NSWorkspace.shared.activateFileViewerSelecting([target])
            }
        }

        private func reportFailure(of navigation: WKNavigation?, error: any Error) {
            guard let navigation, navigation === ownNavigation,
                  !HTMLPreviewConfiguration.isCancellation(error) else { return }
            let path = shownPath ?? ""
            logger.error(
                "unable to render \(path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            onLoadFailed?()
        }
    }
}
