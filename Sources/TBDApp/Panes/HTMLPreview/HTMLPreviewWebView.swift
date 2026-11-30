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
        userActivation.recordMouseDown(button: event.buttonNumber)
        super.mouseDown(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        userActivation.recordMouseUp(button: event.buttonNumber)
        super.mouseUp(with: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        userActivation.recordMouseDown(button: event.buttonNumber)
        super.otherMouseDown(with: event)
    }

    override func otherMouseUp(with event: NSEvent) {
        userActivation.recordMouseUp(button: event.buttonNumber)
        super.otherMouseUp(with: event)
    }

    override func keyDown(with event: NSEvent) {
        userActivation.recordKeyDown(isRepeat: event.isARepeat)
        super.keyDown(with: event)
    }
}

// MARK: - HTMLPreviewOwnNavigation

/// The revision of the file on screen, and the navigation the view started
/// to show it: the only navigation whose failure the view reports and whose
/// finish restores the scroll position. The page's own navigations are its
/// business.
///
/// A new revision disowns the previous one's navigation as soon as it
/// arrives. Its reload starts later, once a script has read the scroll
/// offset, and the pane has already installed the new revision's failure
/// handler; a late failure of the old load would otherwise land on the new
/// revision and keep "Unable to render this file." over a good file.
///
/// Generic so a test can stand in for `WKNavigation`, which only WebKit makes.
struct HTMLPreviewOwnNavigation<Navigation: AnyObject> {
    /// The revision on screen, or nil before the first.
    private(set) var revision: Int?
    private var navigation: Navigation?

    /// `revision` is on screen; no navigation is the view's own until
    /// `started` names one.
    mutating func show(revision: Int) {
        self.revision = revision
        navigation = nil
    }

    /// The view started `navigation` to load the revision on screen.
    mutating func started(_ navigation: Navigation?) {
        self.navigation = navigation
    }

    /// Whether `navigation` is the one the view started for the revision on
    /// screen.
    func owns(_ navigation: Navigation?) -> Bool {
        guard let navigation, let own = self.navigation else { return false }
        return navigation === own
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
        /// The pane's own path for the file, as the header shows it.
        private var shownPath: String?
        /// What the view loaded for `shownPath`.
        private var loadTarget: HTMLPreviewLoadTarget?
        /// The revision on screen, and the navigation started for it.
        private var own = HTMLPreviewOwnNavigation<WKNavigation>()
        /// Where to scroll once the reload in place finishes.
        private var pendingScroll: CGPoint?

        func show(filePath: String, worktreePath: String, revision: Int, in webView: WKWebView) {
            self.webView = webView
            if filePath != shownPath {
                let target = HTMLPreviewConfiguration.loadTarget(
                    forFile: URL(fileURLWithPath: filePath, isDirectory: false),
                    worktreeRoot: worktreePath)
                // SwiftUI keeps this web view when the path changes, so an
                // input event aimed at the old file must not let the new
                // file's scripts leave the pane.
                userActivation.consume()
                shownPath = filePath
                loadTarget = target
                pendingScroll = nil
                own.show(revision: revision)
                let navigation = webView.loadFileURL(
                    target.url, allowingReadAccessTo: target.readAccessRoot)
                own.started(navigation)
            } else if revision != own.revision {
                // Disowns the previous revision's load now, not when the
                // reload below starts: `update` has already installed this
                // revision's `onLoadFailed`.
                own.show(revision: revision)
                reloadKeepingScrollPosition(webView)
            }
        }

        /// Reads the page's scroll offset, then reloads. Best effort: a page
        /// whose script fails, or that reports no offset, reloads at the top.
        private func reloadKeepingScrollPosition(_ webView: WKWebView) {
            let path = shownPath
            let revision = own.revision
            // Captures only the coordinator: a web view is not `Sendable`.
            webView.evaluateJavaScript("[window.scrollX, window.scrollY]") { [weak self] result, _ in
                // A newer path or revision has taken over since the read.
                guard let self, let loadedWebView = self.webView,
                      self.shownPath == path, self.own.revision == revision else { return }
                self.pendingScroll = HTMLPreviewConfiguration.scrollPosition(from: result)
                self.reloadInPlace(loadedWebView)
            }
        }

        private func reloadInPlace(_ webView: WKWebView) {
            guard let loadTarget else { return }
            let navigation: WKNavigation?
            if let current = webView.url,
               HTMLPreviewConfiguration.isShownFile(current, shownFile: loadTarget.url) {
                // WebKit's own `reload()`, which also refreshes the page's
                // styles and scripts. `WebviewPaneView.swift` adds a `Void`
                // `reload()` to every `WKWebView`, so name the right one.
                let webKitReload: (WKWebView) -> () -> WKNavigation? = WKWebView.reload
                navigation = webKitReload(webView)()
            } else {
                // The page moved off its file (`history.pushState`): load the
                // file itself again.
                navigation = webView.loadFileURL(
                    loadTarget.url, allowingReadAccessTo: loadTarget.readAccessRoot)
            }
            own.started(navigation)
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
            guard own.owns(navigation), let scroll = pendingScroll else { return }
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
            guard let loadTarget else { return .cancel }
            return HTMLPreviewConfiguration.policy(
                for: navigationAction.request.url,
                shownFile: loadTarget.url,
                isMainFrame: navigationAction.targetFrame?.isMainFrame ?? true,
                hasUserActivation: userActivation.isActive
            )
        }

        /// Carries out a decision that leaves the page, and uses up the user
        /// activation it was granted on: each click or key press allows one
        /// exit, so a script on a timer cannot turn one click into many
        /// browser tabs. `.allowInPlace` and `.cancel` do nothing here: an
        /// in-place navigation is WebKit's to perform, and a new-window request
        /// for the page itself has nowhere else to go.
        private func apply(_ decision: HTMLNavigationPolicy) {
            switch decision {
            case .allowInPlace, .cancel:
                return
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
            userActivation.consume()
        }

        private func reportFailure(of navigation: WKNavigation?, error: any Error) {
            guard own.owns(navigation),
                  !HTMLPreviewConfiguration.isCancellation(error) else { return }
            let path = shownPath ?? ""
            logger.error(
                "unable to render \(path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            onLoadFailed?()
        }
    }
}
