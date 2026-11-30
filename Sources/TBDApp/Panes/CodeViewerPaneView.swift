import SwiftUI
import AppKit
@preconcurrency import Highlightr
import TBDShared

// MARK: - CodeViewerPaneView

/// Preference key that child views set to signal renderable content is present.
struct HasRenderableContentKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

/// Files that have a rich view in addition to their highlighted source: a
/// markdown file renders as a document, an HTML file as a web page, and a CSV
/// or TSV file shows as a table.
///
/// The document half reads `InPaneDocuments`, the set the navigation policies
/// use to decide that a link should navigate this pane, so the pane can always
/// render what a click routes here. The table half reads
/// `DelimitedTextParser.tableExtensions`; no link routes a table here, because
/// the policies open only markdown and HTML in the pane.
private func isRenderableFile(_ path: String) -> Bool {
    let ext = (path as NSString).pathExtension.lowercased()
    return InPaneDocuments.extensions.contains(ext)
        || DelimitedTextParser.tableExtensions.contains(ext)
}

/// Decides whether a file's rich view, a rendered markdown document, a
/// rendered HTML page or a CSV or TSV table, owns the whole code-viewer pane
/// instead of being stacked inside the pane's `ScrollView`.
///
/// All three views scroll themselves: the document and the page are each a
/// `WKWebView` and the table an `NSScrollView`, and none has a height of its
/// own. Inside a `ScrollView` the vertical proposal is unbounded, so the view
/// resolves to its ideal height — zero — and the pane paints nothing but its
/// background. A rich view therefore replaces the `ScrollView` outright and
/// scrolls internally.
///
/// Only a *single* selected file qualifies. A multi-file selection would hit
/// the same zero-height collapse, and stacking N internally-scrolling views
/// needs a layout design of its own, so a markdown, HTML, CSV or TSV file in a
/// multi-file selection shows its highlighted source instead.
enum RichViewPaneLayout {
    static func usesFullPane(
        showSourceCode: Bool,
        selectedFiles: [String]
    ) -> Bool {
        guard !showSourceCode, selectedFiles.count == 1 else { return false }
        return isRenderableFile(selectedFiles[0])
    }
}

struct CodeViewerPaneView: View {
    let path: String
    let worktreePath: String
    let showSourceCode: Bool
    /// Points the ENCLOSING pane at another file. The pane's identity is its
    /// `PaneContent.codeViewer(id:path:)`, so a navigation that only touched
    /// this view's `selectedFiles` would leave the header title, the header
    /// context menu, the slot's history and the persisted layout on the
    /// previous document. Raised by `openLinkedFile`.
    let onNavigate: (String) -> Void

    @State private var selectedFiles: [String] = []
    @AppStorage("codeViewer.showSidebar") private var showSidebar = false

    /// Computed rather than stored: a `private` stored property would drag the
    /// synthesized memberwise initializer down to `private` too, breaking the
    /// pane's call sites.
    private var usesFullPane: Bool {
        RichViewPaneLayout.usesFullPane(
            showSourceCode: showSourceCode,
            selectedFiles: selectedFiles
        )
    }

    var body: some View {
        HStack(spacing: 0) {
            if showSidebar {
                CodeViewerSidebar(
                    worktreePath: worktreePath,
                    selectedFiles: $selectedFiles,
                    revealPath: path
                )
                .frame(width: 200)
                .transition(.move(edge: .leading))

                Divider()
                    .transition(.move(edge: .leading))
            }

            // Code preview
            if usesFullPane {
                // Deliberately OUTSIDE the `.colorScheme(.dark)` forcing below:
                // that modifier propagates into AppKit-hosted views (SwiftUI
                // sets the hosted NSView's NSAppearance from it), which would
                // make the markdown and HTML WKWebViews resolve
                // `prefers-color-scheme: dark`, and the table's NSTableView
                // draw in dark colours, regardless of the user's actual system
                // setting. Leaving this branch on the ambient appearance lets
                // the rendered document, the page and the table track
                // light/dark live, the way `MarkdownWebView` intends.
                //
                // All three views scroll themselves; wrapping any of them in
                // the pane's ScrollView collapses it to zero height. See
                // `RichViewPaneLayout`.
                FilePreviewView(
                    filePath: selectedFiles[0],
                    worktreePath: worktreePath,
                    showSourceCode: showSourceCode,
                    rendersRichView: true,
                    onOpenFile: { openLinkedFile($0) },
                    fillsViewport: true
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Group {
                    if selectedFiles.isEmpty {
                        emptyState
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(selectedFiles, id: \.self) { filePath in
                                    if selectedFiles.count > 1 {
                                        fileHeader(filePath)
                                    }
                                    // Never a rich view here: a webview or a
                                    // table nested in this ScrollView has no
                                    // height. A markdown, HTML, CSV or TSV
                                    // file reaches this stack only in source
                                    // mode or a multi-file selection — see
                                    // `RichViewPaneLayout`.
                                    FilePreviewView(
                                        filePath: filePath,
                                        worktreePath: worktreePath,
                                        showSourceCode: showSourceCode,
                                        rendersRichView: false,
                                        onOpenFile: { openLinkedFile($0) },
                                        fillsViewport: selectedFiles.count == 1
                                    )
                                }
                            }
                        }
                    }
                }
                .background(highlightrBackgroundColor)
                .colorScheme(.dark)
            }
        }
        // Only a single markdown, HTML, CSV or TSV selection has a rich view
        // to toggle to; a multi-file selection always shows source (see
        // `RichViewPaneLayout`).
        .preference(
            key: HasRenderableContentKey.self,
            value: selectedFiles.count == 1 && isRenderableFile(selectedFiles[0])
        )
        .onAppear {
            if !path.isEmpty && FileManager.default.fileExists(atPath: path) {
                selectedFiles = [path]
            }
        }
        .onChange(of: path) { _, newPath in
            if !newPath.isEmpty && FileManager.default.fileExists(atPath: newPath) {
                selectedFiles = [newPath]
            }
        }
    }

    /// A link in a rendered markdown document or HTML page that points at
    /// another markdown or HTML file navigates this pane, the way picking the
    /// file in the sidebar would.
    ///
    /// The navigation goes UP rather than into `selectedFiles`: the enclosing
    /// pane owns the path, and `onChange(of: path)` brings the selection along
    /// once the new content arrives.
    ///
    /// `MarkdownLinkNavigation` re-judges worktree containment here, where the
    /// root is known — the navigation policy is pure and cannot — and rejects
    /// a path that vanished between render and click.
    private func openLinkedFile(_ url: URL) {
        guard let target = MarkdownLinkNavigation.target(
            for: url, worktreeRoot: worktreePath) else { return }
        onNavigate(target)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "doc.text")
                .font(.system(size: 40))
                .foregroundStyle(.tertiary)
            Text("Select a file to view")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func fileHeader(_ path: String) -> some View {
        HStack {
            Image(systemName: "doc.text")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(URL(fileURLWithPath: path).lastPathComponent)
                .font(.caption)
                .fontWeight(.medium)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.08))
    }
}

// MARK: - FilePreviewView

/// Routes a file to its preview, in this order: rendered markdown (when the
/// pane asks for a rich view) → `RenderedContentView`, rendered HTML (when the
/// pane asks for a rich view) → `RenderedHTMLView`, a CSV or TSV file that
/// reads as text (when the pane asks for a rich view) →
/// `DelimitedTablePreview`, images → native NSImage, text →
/// syntax-highlighted code, audio or video the system can play →
/// `MediaPreviewView`, anything else → `BinaryFallbackView`, with Quick Look
/// and Reveal in Finder.
///
/// `FilePreviewClassifier` makes that decision in a `.task` keyed on the path,
/// the revision and whether the pane asks for a rich view, never in `body`:
/// the text sniff reads the file on a detached task, off the main actor, and
/// the media check queries Launch Services once per extension. A task
/// cancelled while the sniff runs drops its result. The result is kept with
/// the path it was made for, and `body` uses it only while that path is still
/// the one shown; until then it shows a 1 pt placeholder rather than the
/// previous file's view. It deliberately does not compare the revision. A
/// rewrite keeps the previous kind until the new one arrives, so the same
/// branch, and with it the same `RenderedContentView`, `RenderedHTMLView`,
/// `DelimitedTablePreview` or `MediaPlayerView`, stays mounted and reloads in
/// place instead of being rebuilt on every write.
///
/// File-watching plumbing intentionally avoids `@StateObject` /
/// `ObservableObject` / `@Published` — see the doc-comment on
/// `FileWatcher` for the SIGTRAP that taught us why. The watcher exposes
/// changes as an `AsyncStream<Void>` consumed inside `.task(id: filePath)`;
/// when the task is cancelled (path change, view teardown) the stream's
/// `onTermination` cancels the dispatch source, closing the FD via its
/// cancel handler. SwiftUI just observes the `revision` Int.
struct FilePreviewView: View {
    let filePath: String
    /// Trust boundary for local image inlining in the rendered markdown path,
    /// and for the files a rendered HTML page may load.
    let worktreePath: String
    let showSourceCode: Bool
    /// Decided by the pane: only the pane knows whether this preview owns the
    /// full height a rich view needs, a webview or the table. When false, a
    /// markdown, HTML, CSV or TSV file is classified like any other file, so a
    /// text one shows its highlighted source.
    let rendersRichView: Bool
    /// Where a link to a repo-local markdown or HTML file goes. Only the
    /// rendered markdown and HTML views raise it.
    let onOpenFile: (URL) -> Void
    /// True when this is the only file in the pane, so a video or the audio
    /// view sizes itself to the pane's visible area. False in a multi-file
    /// stack, where a video takes a 16:9 frame and the audio view its own
    /// height.
    let fillsViewport: Bool

    @State private var revision: Int = 0
    @State private var classified: Classified?
    private let watcher = FileWatcher()

    /// A classification and the path it was made for.
    private struct Classified: Equatable {
        let path: String
        let kind: FilePreviewKind
    }

    var body: some View {
        Group {
            if let classified, classified.path == filePath {
                switch classified.kind {
                case .renderedMarkdown:
                    RenderedContentView(
                        filePath: filePath,
                        worktreePath: worktreePath,
                        revision: revision,
                        onOpenFile: onOpenFile
                    )
                case .renderedHTML:
                    RenderedHTMLView(
                        filePath: filePath,
                        worktreePath: worktreePath,
                        revision: revision,
                        onOpenFile: onOpenFile
                    )
                case .table:
                    DelimitedTablePreview(filePath: filePath, revision: revision)
                case .image:
                    ImagePreviewView(filePath: filePath, revision: revision)
                case .text:
                    HighlightedCodeView(filePath: filePath, revision: revision)
                case .audio, .video:
                    MediaPreviewView(
                        filePath: filePath,
                        revision: revision,
                        isVideo: classified.kind == .video,
                        fillsViewport: fillsViewport
                    )
                case .unpreviewable:
                    BinaryFallbackView(filePath: filePath)
                }
            } else {
                // Not classified yet, or classified for the previous path.
                Color.clear.frame(height: 1)
            }
        }
        .task(id: "\(filePath)#\(revision)#\(rendersRichView && !showSourceCode)") {
            let kind = await FilePreviewClassifier.shared.kind(
                forPath: filePath,
                rendersRichView: rendersRichView && !showSourceCode
            )
            // Cancelled while the sniff ran: a newer task owns `classified`.
            guard !Task.isCancelled else { return }
            let next = Classified(path: filePath, kind: kind)
            // Assigned only on a change, so a rewrite that keeps the kind
            // costs no update of this view.
            if next != classified {
                classified = next
            }
        }
        .task(id: filePath) {
            // Each filePath change starts a fresh stream. Iterating it
            // inside `.task` ties FD lifetime to this view: when the task
            // is cancelled (path change, view teardown), the stream's
            // iterator is dropped, `onTermination` fires, and the dispatch
            // source is cancelled — which closes the FD via its cancel
            // handler. SwiftUI re-renders the leaf view on each yield, and
            // its `.task(id: "<path>#<rev>")` reloads the file contents.
            for await _ in watcher.changes(for: filePath) {
                revision &+= 1
            }
        }
    }
}

// MARK: - RenderedContentView

private struct RenderedContentView: View {
    let filePath: String
    let worktreePath: String
    let revision: Int
    let onOpenFile: (URL) -> Void
    @State private var loadError: String?
    @State private var renderedHTML: String?
    /// The path `renderedHTML` belongs to. `@State` survives a `filePath`
    /// change because this view is not `.id(filePath)`-keyed, so without this
    /// a file switch would briefly paint the previous file's HTML.
    @State private var renderedPath: String?
    /// Bumped when the resolved user stylesheet changes on disk, which
    /// re-keys `loadContent`'s `.task(id:)` and re-renders the visible document.
    @State private var cssRevision: Int = 0
    /// The CSS actually inlined into `renderedHTML`. Compared against a fresh
    /// resolution so a filesystem event that does not change the effective
    /// stylesheet — a sibling theme file being written, or the second of the
    /// two events an atomic rename-replace produces — costs no re-render.
    @State private var appliedCSS: String?

    /// Two watchers, deliberately: one on the stylesheet file (catches in-place
    /// writes and, via `FileWatcher`'s own re-open, atomic rename-replace), one
    /// on the themes directory (catches the file being *created* after the
    /// viewer opened, which a file watcher cannot see because there is no inode
    /// to open yet).
    private let stylesheetWatcher = FileWatcher()
    private let themesDirWatcher = FileWatcher()

    /// Where the selected theme's stylesheet lives, or nil when no theme is
    /// selected (the bundled default is in force and nothing can change it).
    private var stylesheetPath: String? {
        MarkdownStylesheet.userStylesheetURL()?.path
    }

    var body: some View {
        Group {
            if let error = loadError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(12)
            } else if let renderedHTML {
                MarkdownWebView(html: renderedHTML, onOpenFile: onOpenFile)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: "\(filePath)#\(revision)#\(cssRevision)") {
            await loadContent()
        }
        // Re-armed on every `cssRevision` bump, which is what recovers a watch
        // whose stream finished because the stylesheet was deleted, and what
        // picks up a file that did not exist when the viewer opened.
        .task(id: "md-css-file#\(stylesheetPath ?? "")#\(cssRevision)") {
            guard let path = stylesheetPath else { return }
            for await _ in stylesheetWatcher.changes(for: path) {
                reloadStylesheetIfChanged()
            }
        }
        .task(id: "md-css-dir#\(stylesheetPath ?? "")") {
            guard stylesheetPath != nil else { return }
            let directory = TBDConstants.markdownThemesDir
            guard MarkdownStylesheet.ensureThemesDirectoryExists(directory) else { return }
            for await _ in themesDirWatcher.changes(for: directory.path) {
                reloadStylesheetIfChanged()
            }
        }
    }

    /// Bump only when the stylesheet the next render would use actually differs
    /// from the one already on screen.
    private func reloadStylesheetIfChanged() {
        guard MarkdownStylesheet.resolve() != appliedCSS else { return }
        cssRevision &+= 1
    }

    private func loadContent() async {
        loadError = nil
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: filePath),
           let size = attrs[.size] as? UInt64, size > 1_048_576 {
            loadError = "File too large to preview (\(size / 1024)KB)"
            return
        }
        // Clear ONLY on a file switch. Clearing unconditionally on every
        // `revision` bump would remove `MarkdownWebView` from the hierarchy,
        // tearing down the WKWebView and its coordinator — defeating the
        // in-place swap in `updateNSView` and costing a blank flash plus a
        // scroll reset on every save.
        if renderedPath != filePath { renderedHTML = nil }
        renderedPath = filePath

        // Resolved per render, never cached: that is what lets an edit to the
        // user stylesheet show up without relaunching the app.
        let css = MarkdownStylesheet.resolve()
        appliedCSS = css
        let html = await MarkdownRenderService.shared.render(
            path: filePath,
            worktreeRoot: worktreePath,
            css: css
        )
        guard !Task.isCancelled else { return }
        renderedHTML = html
        if html == nil { loadError = "Unable to render this file." }
    }
}

// MARK: - ImagePreviewView

private struct ImagePreviewView: View {
    let filePath: String
    let revision: Int
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(12)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "photo")
                        .font(.system(size: 40))
                        .foregroundStyle(.tertiary)
                    Text("Could not load image")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: "\(filePath)#\(revision)") {
            image = NSImage(contentsOfFile: filePath)
        }
    }
}

// MARK: - HighlightedCodeView

private struct HighlightedCodeView: View {
    let filePath: String
    let revision: Int
    @State private var attributedContent: NSAttributedString?
    @State private var loadError: String?

    var body: some View {
        Group {
            if let error = loadError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(12)
            } else if let content = attributedContent {
                Text(AttributedString(content))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 100)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: "\(filePath)#\(revision)") {
            await loadAndHighlight()
        }
    }

    private func loadAndHighlight() async {
        let result = await CodeViewerHighlightService.shared.loadAndHighlight(path: filePath)
        // `.task(id:)` cancelled us mid-highlight (rapid file switch / teardown):
        // a newer task owns this view's state now, so drop the stale result.
        guard !Task.isCancelled else { return }
        switch result {
        case .highlighted(let text):
            attributedContent = text
        case .tooLarge(let sizeKB):
            loadError = "File too large to preview (\(sizeKB)KB)"
        case .unreadable:
            loadError = "Could not read file"
        }
    }
}

// MARK: - Syntax Highlighting

/// atom-one-dark's background (#282c34), hardcoded so rendering the pane never
/// creates the Highlightr JavaScriptCore VM on the main thread just to read a
/// color. Must match the theme `CodeViewerHighlightService` sets.
private let highlightrBackgroundColor = Color(
    red: 0x28 / 255.0, green: 0x2C / 255.0, blue: 0x34 / 255.0
)

/// Result of an off-main file load + highlight for the code viewer.
/// `@unchecked` because `NSAttributedString` lacks a `Sendable` conformance:
/// the string is freshly built on the highlight queue, never mutated after,
/// and handed across exactly once.
private enum CodeViewerLoadResult: @unchecked Sendable {
    case highlighted(NSAttributedString)
    case tooLarge(sizeKB: UInt64)
    case unreadable
}

/// Off-main file read + syntax highlighter for the code viewer pane — the same
/// JSC-VM-on-main freeze class `CodeHighlightService` fixed for the transcript
/// (#129 / PR #308).
///
/// `Highlightr` wraps highlight.js inside a JavaScriptCore VM: creating the VM
/// and running highlight.js can stall the calling thread for seconds. This
/// service confines the lazily-created `Highlightr` — and every call into it —
/// to a dedicated serial queue (JSContext is thread-confined), and reads the
/// file there too, so opening a file never blocks the main thread.
///
/// `@unchecked Sendable`: the only mutable state (the lazy `Highlightr`) is
/// confined to `queue`, so access is serialized at runtime rather than checked
/// by the compiler — the same guarantee `CodeHighlightService` relies on.
private final class CodeViewerHighlightService: @unchecked Sendable {
    static let shared = CodeViewerHighlightService()

    private let queue = DispatchQueue(label: "com.tbd.code-viewer-highlight", qos: .userInitiated)

    /// Created lazily ON `queue` and only ever touched there.
    private var highlightr: Highlightr?
    private var didCreateHighlightr = false

    private init() {}

    /// Lazily create the `Highlightr` (MUST run on `queue`).
    private func makeHighlightrIfNeeded() -> Highlightr? {
        if !didCreateHighlightr {
            didCreateHighlightr = true
            let h = Highlightr()
            h?.setTheme(to: "atom-one-dark")
            highlightr = h
        }
        return highlightr
    }

    /// Read `path` and syntax-highlight its contents, entirely off the
    /// caller's thread. Callers publish the result back on the main actor.
    func loadAndHighlight(path: String) async -> CodeViewerLoadResult {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: loadAndHighlightNow(path: path))
            }
        }
    }

    /// MUST run on `queue`.
    private func loadAndHighlightNow(path: String) -> CodeViewerLoadResult {
        // Guard against large files (>1MB) to prevent memory pressure
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: path),
           let size = attrs[.size] as? UInt64, size > 1_048_576 {
            return .tooLarge(sizeKB: size / 1024)
        }
        guard let code = try? String(contentsOfFile: path, encoding: .utf8) else {
            return .unreadable
        }

        let lang = languageForFilename(path)
        let monoFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        guard let highlightr = makeHighlightrIfNeeded(),
              let highlighted = highlightr.highlight(code, as: lang) else {
            return .highlighted(NSAttributedString(string: code, attributes: [.font: monoFont]))
        }

        let mutable = NSMutableAttributedString(attributedString: highlighted)
        // Override font to consistent monospace
        mutable.addAttribute(.font, value: monoFont, range: NSRange(location: 0, length: mutable.length))
        return .highlighted(NSAttributedString(attributedString: mutable))
    }
}

private func languageForFilename(_ filename: String) -> String? {
    let ext = (filename as NSString).pathExtension.lowercased()
    let map: [String: String] = [
        "swift": "swift", "ts": "typescript", "tsx": "typescript", "js": "javascript",
        "jsx": "javascript", "py": "python", "rb": "ruby", "go": "go", "rs": "rust",
        "java": "java", "kt": "kotlin", "cpp": "cpp", "c": "c", "h": "c", "hpp": "cpp",
        "cs": "csharp", "css": "css", "scss": "scss", "html": "xml", "htm": "xml", "xml": "xml",
        "json": "json", "yaml": "yaml", "yml": "yaml", "toml": "ini", "sql": "sql",
        "sh": "bash", "bash": "bash", "zsh": "bash", "md": "markdown",
        "graphql": "graphql", "gql": "graphql",
    ]
    return map[ext]
}

// MARK: - CodeViewerSidebar

struct CodeViewerSidebar: View {
    let worktreePath: String
    @Binding var selectedFiles: [String]
    var revealPath: String = ""
    @State private var expandedDirs: Set<String> = []
    @State private var entries: [FileEntry] = []
    @State private var scrollTargetID: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Files")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(entries, id: \.path) { entry in
                        FileEntryRow(
                            entry: entry,
                            isExpanded: expandedDirs.contains(entry.path),
                            isSelected: selectedFiles.contains(entry.path),
                            onToggleDir: { toggleDir(entry.path) },
                            onSelectFile: { selectFile(entry.path, event: NSApp.currentEvent) }
                        )
                        .id(entry.path)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollPosition(id: $scrollTargetID, anchor: .center)
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .task(id: worktreePath) {
            loadTopLevel()
            revealFile()
        }
        .onChange(of: revealPath) {
            revealFile()
        }
    }

    private func loadTopLevel() {
        guard !worktreePath.isEmpty else { return }
        entries = listDirectory(worktreePath, depth: 0)
    }

    /// Expand all ancestor directories so `revealPath` is visible in the tree,
    /// then scroll to it via `scrollPosition(id:)` binding.
    private func revealFile() {
        guard !revealPath.isEmpty,
              revealPath.hasPrefix(worktreePath + "/") else { return }

        let relative = revealPath.replacingOccurrences(of: worktreePath + "/", with: "")
        let components = relative.components(separatedBy: "/")
        // Expand each ancestor directory (all but the last component which is the file)
        var currentPath = worktreePath
        for component in components.dropLast() {
            currentPath += "/" + component
            if !expandedDirs.contains(currentPath) {
                expandedDirs.insert(currentPath)
                let depth = depthOf(currentPath)
                let children = listDirectory(currentPath, depth: depth + 1)
                if let idx = entries.firstIndex(where: { $0.path == currentPath }) {
                    entries.insert(contentsOf: children, at: idx + 1)
                }
            }
        }

        // Defer to next run loop so SwiftUI processes the entries mutation first
        Task { @MainActor in
            scrollTargetID = revealPath
        }
    }

    private func toggleDir(_ path: String) {
        if expandedDirs.contains(path) {
            expandedDirs.remove(path)
            entries.removeAll { $0.path.hasPrefix(path + "/") }
        } else {
            expandedDirs.insert(path)
            let children = listDirectory(path, depth: depthOf(path) + 1)
            if let idx = entries.firstIndex(where: { $0.path == path }) {
                entries.insert(contentsOf: children, at: idx + 1)
            }
        }
    }

    private func selectFile(_ path: String, event: NSEvent?) {
        if event?.modifierFlags.contains(.command) == true {
            if selectedFiles.contains(path) {
                selectedFiles.removeAll { $0 == path }
            } else {
                selectedFiles.append(path)
            }
        } else {
            selectedFiles = [path]
        }
    }

    private func depthOf(_ path: String) -> Int {
        let relative = path.replacingOccurrences(of: worktreePath + "/", with: "")
        return relative.components(separatedBy: "/").count - 1
    }

    private func listDirectory(_ dir: String, depth: Int) -> [FileEntry] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: dir) else { return [] }
        // Stat each entry exactly once up front — the old sort comparator
        // re-statted both sides of every comparison, O(n log n) blocking
        // syscalls on the main thread.
        let unsorted = items
            .filter { !$0.hasPrefix(".") }
            .map { name -> FileEntry in
                let fullPath = dir + "/" + name
                var isDir: ObjCBool = false
                fm.fileExists(atPath: fullPath, isDirectory: &isDir)
                return FileEntry(path: fullPath, name: name, isDirectory: isDir.boolValue, depth: depth)
            }
        return FileEntry.sortedForListing(unsorted)
    }
}

struct FileEntry {
    let path: String
    let name: String
    let isDirectory: Bool
    let depth: Int

    /// Directories first, then case-insensitive name order — comparing the
    /// precomputed `isDirectory` flags so sorting never touches the filesystem.
    static func sortedForListing(_ entries: [FileEntry]) -> [FileEntry] {
        entries.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }
}

private struct FileEntryRow: View {
    let entry: FileEntry
    let isExpanded: Bool
    let isSelected: Bool
    let onToggleDir: () -> Void
    let onSelectFile: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button {
            if entry.isDirectory {
                onToggleDir()
            } else {
                onSelectFile()
            }
        } label: {
            HStack(spacing: 4) {
                if entry.isDirectory {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8))
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                } else {
                    Color.clear.frame(width: 10)
                }

                Image(systemName: entry.isDirectory ? "folder" : "doc")
                    .font(.caption2)
                    .foregroundStyle(entry.isDirectory ? .blue : .secondary)

                Text(entry.name)
                    .font(.system(size: 11))
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer()
            }
            .padding(.leading, CGFloat(entry.depth) * 16 + 8)
            .padding(.vertical, 3)
            .background(
                isSelected ? Color.accentColor.opacity(0.2) :
                (isHovered ? Color.primary.opacity(0.05) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}
