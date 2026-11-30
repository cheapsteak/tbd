import Foundation
import Testing
import WebKit
@testable import TBDApp

/// Tier 1. The HTML preview's trust rules, which are pure so every rule is a
/// unit test: WebKit's navigation callbacks never fire under `swift test`.
/// See `docs/specs/2026-11-30-html-file-preview-design.md`.
@Suite("HTMLPreviewConfiguration")
struct HTMLPreviewConfigurationTests {

    private static let shownFile = URL(fileURLWithPath: "/repo/docs/report.html", isDirectory: false)

    private static func policy(
        _ raw: String?,
        mainFrame: Bool = true,
        activation: Bool
    ) -> HTMLNavigationPolicy {
        HTMLPreviewConfiguration.policy(
            for: raw.flatMap { URL(string: $0) },
            shownFile: shownFile,
            isMainFrame: mainFrame,
            hasUserActivation: activation
        )
    }

    // MARK: - Configuration

    @Test("scripts are on")
    @MainActor
    func scriptsOn() {
        #expect(HTMLPreviewConfiguration.make()
            .defaultWebpagePreferences.allowsContentJavaScript)
    }

    @Test("the data store is non-persistent")
    @MainActor
    func nonPersistentStore() {
        #expect(HTMLPreviewConfiguration.make().websiteDataStore.isPersistent == false)
    }

    @Test("scripts cannot open windows by themselves")
    @MainActor
    func noAutomaticWindows() {
        #expect(HTMLPreviewConfiguration.make()
            .preferences.javaScriptCanOpenWindowsAutomatically == false)
    }

    @Test("all audio and video needs a user action to play")
    @MainActor
    func mediaNeedsUserAction() {
        #expect(HTMLPreviewConfiguration.make().mediaTypesRequiringUserActionForPlayback == .all)
    }

    @Test("nothing is injected into the page")
    @MainActor
    func nothingInjected() {
        // Tripwire for the "into TBD: nothing" rule: no user script, and no
        // handler for TBD's own scheme or a file-like one.
        let config = HTMLPreviewConfiguration.make()
        #expect(config.userContentController.userScripts.isEmpty)
        #expect(config.urlSchemeHandler(forURLScheme: "tbd") == nil)
        #expect(config.urlSchemeHandler(forURLScheme: "tbd-md") == nil)
    }

    // MARK: - Rule 1: the page itself

    @Test("the shown file stays in place, with or without a fragment, a query or user activation")
    func shownFileStaysInPlace() {
        let raws = [
            "file:///repo/docs/report.html",
            "file:///repo/docs/report.html#section",
            "file:///repo/docs/report.html?tab=2",
            "file:///repo/docs/report.html?tab=2#chart",
        ]
        for raw in raws {
            for activation in [true, false] {
                #expect(Self.policy(raw, activation: activation) == .allowInPlace,
                        "\(raw), activation \(activation)")
            }
        }
    }

    @Test("a file of the same name in another folder is not the page itself")
    func sameNameElsewhereIsAnotherDocument() {
        let url = URL(string: "file:///repo/report.html")!
        #expect(Self.policy(url.absoluteString, activation: true) == .openInPane(url))
        #expect(Self.policy(url.absoluteString, activation: false) == .cancel)
    }

    // MARK: - Rule 2: another document

    @Test("an HTML or markdown file opens in the pane with user activation")
    func documentOpensInPane() {
        let raws = [
            "file:///repo/docs/other.html", "file:///repo/INDEX.HTM",
            "file:///repo/README.md", "file:///repo/notes.markdown",
        ]
        for raw in raws {
            let url = URL(string: raw)!
            #expect(Self.policy(raw, activation: true) == .openInPane(url), "\(raw)")
        }
    }

    @Test("an HTML or markdown file is blocked without user activation")
    func documentBlockedWithoutActivation() {
        // A script can call `link.click()` or set `location.href`; without a
        // real click it must not swap the pane's document.
        for raw in ["file:///repo/docs/other.html", "file:///repo/README.md"] {
            #expect(Self.policy(raw, activation: false) == .cancel, "\(raw)")
        }
    }

    // MARK: - Rule 3: the web

    @Test("http, https and mailto open externally with user activation")
    func webOpensExternally() {
        for raw in ["http://example.com/x", "https://example.com/docs", "HTTPS://example.com/y",
                    "mailto:someone@example.com"] {
            let url = URL(string: raw)!
            #expect(Self.policy(raw, activation: true) == .openExternally(url), "\(raw)")
        }
    }

    @Test("http, https and mailto are blocked without user activation")
    func webBlockedWithoutActivation() {
        // The timer case: a script setting `location.href` with no click.
        for raw in ["http://example.com/x", "https://evil.example/beacon",
                    "mailto:someone@example.com"] {
            #expect(Self.policy(raw, activation: false) == .cancel, "\(raw)")
        }
    }

    // MARK: - Rule 4: any other local file

    @Test("another local file is revealed in Finder with user activation")
    func otherLocalFileRevealed() {
        for raw in ["file:///repo/run.command", "file:///repo/data.csv",
                    "file:///Applications/Evil.app", "file:///repo/noextension"] {
            let url = URL(string: raw)!
            #expect(Self.policy(raw, activation: true) == .revealInFinder(url), "\(raw)")
        }
    }

    @Test("another local file is blocked without user activation")
    func otherLocalFileBlockedWithoutActivation() {
        #expect(Self.policy("file:///repo/run.command", activation: false) == .cancel)
    }

    @Test("no file: URL ever routes to openExternally")
    func fileNeverOpensExternally() {
        // A cloned repo's .app or .command would launch without Gatekeeper's
        // check; whichever way a local file is routed, it is never opened.
        let raws = [
            "file:///repo/docs/other.html", "file:///repo/README.md",
            "file:///repo/run.command", "file:///Applications/Evil.app",
            "FILE:///repo/x.command", "file:///etc/passwd",
        ]
        for raw in raws {
            if case .openExternally = Self.policy(raw, activation: true) {
                Issue.record("file: URL \(raw) routed to openExternally")
            }
        }
    }

    // MARK: - Rule 5: everything else

    @Test("about:, data:, javascript:, blob: and unknown schemes are blocked in the main frame")
    func otherSchemesBlocked() {
        let raws = [
            "about:blank", "about:srcdoc", "data:text/html,hi",
            "data:text/html;base64,PGh0bWw+", "javascript:alert(1)",
            "blob:null/2f6e1b1e-6a43-4c5e-9d1e-9f0d1b2c3d4e",
            "tbd://open?worktree=1", "smb://evil.example/share", "x-unknown:thing",
        ]
        for raw in raws {
            #expect(Self.policy(raw, activation: true) == .cancel, "\(raw)")
        }
    }

    @Test("a main-frame navigation with no URL is blocked")
    func nilURLBlocked() {
        #expect(Self.policy(nil, activation: true) == .cancel)
    }

    // MARK: - Frames

    @Test("a subframe navigation is allowed in place")
    func subframeAllowed() {
        for raw in ["file:///repo/docs/frame.html", "https://example.com/embed",
                    "about:blank", "file:///repo/run.command"] {
            for activation in [true, false] {
                #expect(Self.policy(raw, mainFrame: false, activation: activation) == .allowInPlace,
                        "\(raw), activation \(activation)")
            }
        }
    }

    // MARK: - The pane renders what the policy routes to it

    @Test("the pane renders in place exactly what the policy routes to it")
    func paneRendersWhatThePolicyRoutes() {
        // A file routed to the pane that the pane would not render full-pane
        // would collapse to zero height. Compare the two consumers.
        for ext in ["html", "htm", "HTML", "md", "markdown", "txt", "png", "swift", ""] {
            let url = URL(fileURLWithPath: "/repo/file.\(ext)", isDirectory: false)
            let routesToPane = HTMLPreviewConfiguration.policy(
                for: url, shownFile: Self.shownFile, isMainFrame: true, hasUserActivation: true)
                == .openInPane(url)
            let paneRendersIt = RichViewPaneLayout.usesFullPane(
                showSourceCode: false, selectedFiles: [url.path])
            #expect(routesToPane == paneRendersIt, "disagreement on .\(ext)")
        }
    }

    // MARK: - Read-access root

    @Test("a file inside the worktree may read the whole worktree")
    func insideWorktreeGetsWorktreeRoot() {
        let root = HTMLPreviewConfiguration.readAccessRoot(
            forFile: URL(fileURLWithPath: "/repo/docs/report.html", isDirectory: false),
            worktreeRoot: "/repo")
        #expect(root.path == "/repo")
    }

    @Test("a file outside the worktree may read only its own folder")
    func outsideWorktreeGetsOwnFolder() {
        let root = HTMLPreviewConfiguration.readAccessRoot(
            forFile: URL(fileURLWithPath: "/elsewhere/pages/page.html", isDirectory: false),
            worktreeRoot: "/repo")
        #expect(root.path == "/elsewhere/pages")
    }

    @Test("a sibling folder sharing the worktree's name prefix is outside it")
    func namePrefixSiblingIsOutside() {
        let root = HTMLPreviewConfiguration.readAccessRoot(
            forFile: URL(fileURLWithPath: "/repo-secrets/page.html", isDirectory: false),
            worktreeRoot: "/repo")
        #expect(root.path == "/repo-secrets")
    }

    @Test("a pane with no worktree reads the file's own folder")
    func noWorktreeGetsOwnFolder() {
        let root = HTMLPreviewConfiguration.readAccessRoot(
            forFile: URL(fileURLWithPath: "/repo/docs/report.html", isDirectory: false),
            worktreeRoot: "")
        #expect(root.path == "/repo/docs")
    }

    @Test("a file reached through a symlink that leads outside reads only the folder that holds it")
    func symlinkOutsideGetsOwnFolder() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let worktree = base.appendingPathComponent("worktree", isDirectory: true)
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let page = outside.appendingPathComponent("page.html")
        try Data("<p>hi</p>".utf8).write(to: page)
        let link = worktree.appendingPathComponent("link.html")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: page)

        let root = HTMLPreviewConfiguration.readAccessRoot(forFile: link, worktreeRoot: worktree.path)

        // Never the worktree, which holds the link: the page is outside it.
        #expect(root.resolvingSymlinksInPath().path != worktree.resolvingSymlinksInPath().path)
        #expect(root.resolvingSymlinksInPath().path == outside.resolvingSymlinksInPath().path)
    }

    // MARK: - Load failures

    @Test("a cancelled load is not a failure to render")
    func cancellationsAreNotFailures() {
        #expect(HTMLPreviewConfiguration.isCancellation(
            NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)))
        // Frame load interrupted by policy change: every policy `.cancel`.
        #expect(HTMLPreviewConfiguration.isCancellation(
            NSError(domain: "WebKitErrorDomain", code: 102)))
    }

    @Test("a real load error is a failure to render")
    func realErrorsAreFailures() {
        let errors = [
            NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist),
            NSError(domain: NSURLErrorDomain, code: NSURLErrorNoPermissionsToReadFile),
            NSError(domain: "WebKitErrorDomain", code: 101),
            NSError(domain: NSCocoaErrorDomain, code: NSURLErrorCancelled),
        ]
        for error in errors {
            #expect(!HTMLPreviewConfiguration.isCancellation(error), "\(error)")
        }
    }

    // MARK: - Scroll position

    @Test("two numbers are a scroll position")
    func scrollPositionParsed() {
        let result: Any = [NSNumber(value: 120), NSNumber(value: 340.5)]
        #expect(HTMLPreviewConfiguration.scrollPosition(from: result) == CGPoint(x: 120, y: 340.5))
    }

    @Test("anything else is no scroll position")
    func scrollPositionRejected() {
        let results: [Any?] = [
            nil, "120,340", [NSNumber(value: 1)],
            [NSNumber(value: 1), NSNumber(value: 2), NSNumber(value: 3)],
            [NSNumber(value: Double.nan), NSNumber(value: 0)],
        ]
        for result in results {
            #expect(HTMLPreviewConfiguration.scrollPosition(from: result) == nil)
        }
    }
}
