import Foundation

/// The documents the code-viewer pane renders in place: markdown as a
/// rendered document, HTML as a web page.
///
/// One set for every reader, so a link can never route to the pane a file the
/// pane cannot render. The markdown and HTML navigation policies read it to
/// decide which `file:` links open in the pane, and `isRenderableFile` in
/// `CodeViewerPaneView` reads it, with the CSV and TSV table set, to decide
/// which files have a rich view that takes the whole pane.
enum InPaneDocuments {
    static let extensions: Set<String> = MarkdownWebViewConfiguration.renderableExtensions
        .union(HTMLPreviewConfiguration.renderableExtensions)

    /// Is this a file the pane renders, judged by its extension in any case?
    static func contains(_ url: URL) -> Bool {
        extensions.contains(url.pathExtension.lowercased())
    }
}
