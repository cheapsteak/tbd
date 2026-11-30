# Rendered HTML preview in the file viewer

## Summary

The file viewer pane shows an `.html` or `.htm` file as a rendered web page.
The pane's source button (`</>`), which switches a markdown file between its
rendered view and its source, switches an HTML file between the page and its
highlighted code. A file opens on the page.

The page runs its own scripts, may load things from the internet, and may load
local files from inside its worktree. It cannot reach into TBD. A page can
leave the pane, by opening another file in it, opening a web link in the
browser, or showing a file in Finder, only right after a real click or key
press in the page.

## Why

People and agents write HTML files into worktrees: reports, charts,
explainers, mock-ups. The viewer shows them as code, so to see the page the
user has to find the file and open it in a browser. Markdown already renders
in the pane; HTML should too.

Most such pages need two things the markdown view refuses: scripts, and files
named by relative paths (`./style.css`, `../assets/chart.js`). A markdown-style
view with scripts off and no local file access would show many of them blank
or unstyled. So HTML gets a web view of its own, with its own trust rules,
beside the markdown one.

## Behavior

### Which files render

A file renders as a page when all of these hold:

- its extension is `html` or `htm`, in any case
- it is the only file the pane shows
- the pane is not in source mode

When several files are selected, an HTML file shows its highlighted code in
the pane's scroll view, as markdown, CSV and TSV files do. A view that scrolls
itself has no height inside that scroll view (`RichViewPaneLayout`).

The viewer decides a file's view in this order: rendered markdown, **rendered
HTML**, table, image, text, media, then the "Cannot preview" screen. Like
markdown, the decision is made from the extension alone, with no text sniff.

The source button appears whenever the pane's single file is an HTML file. The
source view highlights `htm` as it does `html`.

### What the page looks like

- The page fills the pane and scrolls itself.
- It draws its own colors, as it would in Safari. A page that sets no
  background shows white. It is not drawn in the dark theme the pane forces on
  highlighted code: the rendered branch sits outside that theme, and WebKit
  answers `prefers-color-scheme` from the system appearance.
- There is no size limit. WebKit reads the file from disk itself. The source
  view keeps its own limit.

### When the file changes

When the HTML file changes on disk, the page reloads in place and keeps its
scroll position. A change to another file the page loads, such as its CSS,
does not reload the page; the viewer watches only the file it shows.

### What the page may do

- **Scripts:** on. They run in WebKit's web content process.
- **Network:** allowed. A page may load fonts, styles, scripts and images from
  the internet, and so may contact servers when it opens.
- **Local files:** the page may load styles, scripts, images and frames from
  files inside the pane's worktree. When the file is not inside the worktree,
  or the pane has no worktree, it may load files from its own folder and below
  only. Containment is judged by the rule markdown already uses
  (`MarkdownWorktreeContainment`: symlinks resolved on both sides). "Its own
  folder" is the folder that really holds the file, with symlinks resolved:
  WebKit grants read access by real path, and a symlink in the worktree that
  points outside must not grant the outside page the worktree. Such a page is
  loaded by its real path too, so its relative files resolve inside the folder
  it was granted.
- **Reading other files' contents:** a script cannot fetch a `file:` URL, read
  a framed file's text or read a loaded image's pixels. WebKit's default stops
  a `file:` page from fetching other `file:` URLs, and treats each file as its
  own origin.
- **Loading another file as a script:** possible, and a known exposure. A page
  can name any file it may load in `<script src>`, and WebKit runs a local
  file whatever its type. When the whole file happens to parse as JavaScript,
  its top-level names become page globals the page can send out. A `.env`
  file whose lines all read `NAME="value"` parses; one with a comment, or an
  unquoted URL anywhere, does not, and nothing runs. Opening the same page in
  Safari or Chrome from disk gives the same exposure.
- **Into TBD:** nothing. The web view has no script message handlers and no
  URL scheme handlers.
- **Storage:** a non-persistent data store. Cookies, local storage and caches
  die with the view.
- **Dialogs, file pickers, downloads:** nothing happens. `alert()`,
  `confirm()` and `prompt()` return at once, an `<input type="file">` opens no
  panel, and a response WebKit cannot show is cancelled.
- **Audio and video:** do not start until the user clicks them.

### Links and other page changes

These rules judge every navigation of the page's main frame. Frames inside
the page load as they would in a browser, within the limits above.

1. **The page itself:** a navigation to the shown file, ignoring the query and
   the fragment, stays in place. This covers the first load, reloads,
   `#section` links and single-page apps that change the fragment or use
   `history.pushState`.
2. **Another document in the worktree:** a `file:` URL to an HTML or markdown
   file opens that file in the pane, the way picking it in the sidebar would.
   The pane re-judges containment and that the target is a regular file
   (`MarkdownLinkNavigation.target`), and drops the click otherwise.
3. **The web:** an `http`, `https` or `mailto` URL opens with
   `NSWorkspace.open`, in the user's browser or mail app.
4. **Any other local file:** shown in Finder. It is never opened, because a
   cloned repo's `.app` or `.command` would launch without Gatekeeper's check.
5. **Everything else:** blocked. This includes `about:`, `data:`,
   `javascript:` and `blob:` in the main frame, and every other scheme.

Rules 2, 3 and 4 also need **user activation**: a real mouse click (left or
middle button) or key press in the web view within the last second. Without it the navigation is
blocked. A script can call `link.click()` or set `location.href`, and WebKit
then reports a link activation, so the navigation type alone proves nothing.
The input event comes from AppKit, which a script cannot reach.

`window.open` and `target="_blank"` follow the same rules. The view never
opens a second web view; it routes the requested URL through rules 1 to 5.

Each click or key press allows one exit. The first navigation that rule 2, 3
or 4 carries out uses the activation up, so a script on a timer cannot turn
one click into many browser tabs, Finder windows or mail drafts. A script that
runs within a second of the click can still use it once, for example to open a
web link. Browsers use up an activation on a pop-up in the same way, and the
result is no worse than the user clicking a link.

The gate also refuses two real gestures that send no click or key press to the
web view: WebKit's right-click "Open Link" and a VoiceOver press. Both fail
closed; the user can click the link instead.

### Markdown links to HTML files

A link in a rendered markdown document to an HTML file inside the worktree
opens that file in the pane, as a link to another markdown file does. Before
this change it showed the file in Finder. The set of files a link may open in
the pane stays the same as the set the pane can render.

## Design

### New units

- **`HTMLPreviewConfiguration`**
  - **What it holds:** the renderable extensions (`html`, `htm`), the
    hardened `WKWebViewConfiguration`, the load target for a file, and the
    navigation policy.
  - **Configuration:** scripts on; non-persistent data store; no script
    message handlers; no URL scheme handlers; scripts may not open windows by
    themselves; all media needs a user action to play.
  - **Load target:** a pure function giving the URL to load and the
    read-access root. A file inside the worktree loads by the path as given,
    with the worktree root. Any other file loads by its real path, symlinks
    resolved, with the real folder that holds it.
  - **Policy:** a pure function from the navigation's URL, the shown file's
    URL, whether the main frame is navigating, and whether user activation is
    present, to one of `allowInPlace`, `openInPane`, `openExternally`,
    `revealInFinder` or `cancel`. Pure, so every rule above is a unit test.
- **User activation tracker**
  - **What it does:** records the time of the last mouse down, mouse up or key
    down that AppKit delivers to the web view, and says whether one happened
    within the last second. An exit uses the activation up. Each mouse button
    has its own press: a button's mouse up renews the activation unless an
    exit used up the one its own mouse down granted, so a press gives one exit
    whether the page leaves on mouse down or on the click, even when other
    buttons are pressed and released in between; a press held longer than a
    second still works, because the release renews it. A repeated key down
    from a held key grants nothing, so a held key gives one exit.
  - **How:** a `WKWebView` subclass overrides `mouseDown`, `mouseUp`,
    `otherMouseDown`, `otherMouseUp` and `keyDown`, records the event, and
    calls `super`. AppKit delivers those events to the web view itself, and only
    after a real input event, so a script cannot cause one. If a WebKit change
    ever routed them to an inner view instead, gated navigations would all be
    blocked: the failure is closed, and the live check catches it.
  - **Time:** read from an injected clock, per the repo's clock rule, so a
    test can step past the one-second window.
- **`HTMLPreviewWebView`**
  - **What it is:** an `NSViewRepresentable` around a `WKWebView` built from
    the configuration. Its coordinator is the navigation delegate and the UI
    delegate.
  - **Loading:** `loadFileURL(_:allowingReadAccessTo:)` with the load target.
    It loads again only when the path changes; a new revision reloads in place
    and keeps the scroll position. Rule 1 compares against the loaded URL.
  - **Sizing:** fills what the container offers, as `MarkdownWebView` does,
    because a `WKWebView` reports no intrinsic size.
  - **Failure:** a load that fails shows "Unable to render this file." in the
    pane. Only a failure of the load the view started for the revision on
    screen counts; a cancellation never does, and neither does a late failure
    of an earlier revision's load.

### Changes to existing code

- **`FilePreviewKind`** gains `.renderedHTML`. `FilePreviewClassifier`
  returns it for an HTML file when the pane asks for its rich view, after the
  markdown check and before the image check.
- **`FilePreviewView`** routes `.renderedHTML` to the new view.
- **`isRenderableFile`** in `CodeViewerPaneView.swift`, which decides whether
  the source button appears and whether the file takes the whole pane, reads
  the HTML extensions too.
- **The in-pane document set:** one shared set, the markdown extensions plus
  the HTML extensions, decides which `file:` links open in the pane. Both the
  markdown policy and the HTML policy read it, so a link can never route to
  the pane a file the pane cannot render.
- **The source view's language map** maps `htm` to the same highlighter
  language as `html`.

### What this change does not need

- **No feature flag.** The page is a new view for one kind of file. It runs
  only when the user opens the file, starts nothing else by itself, deletes
  nothing, and the file's code is one click away on the source button, the
  same arrangement markdown has.
- **No daemon, database or RPC change.** Drawing a file is app-only.
- **No reconciler.** The change creates no durable resource. The data store
  is non-persistent, and no file, process, git ref or tmux object outlives
  the view.

## Testing

Unit tests use Swift Testing and run through `scripts/test.sh`.

- **`HTMLPreviewConfiguration.policy`:**
  - the shown file, with and without a fragment or query, stays in place,
    with and without user activation
  - a worktree HTML or markdown file opens in the pane with activation, and is
    blocked without it
  - `http`, `https` and `mailto` open externally with activation, and are
    blocked without it
  - another local file is revealed in Finder with activation, and is blocked
    without it
  - `about:`, `data:`, `javascript:`, `blob:` and an unknown scheme are
    blocked in the main frame, with activation
  - a subframe navigation is allowed in place
- **Load target:** a file inside the worktree loads by its given path with the
  worktree root; a file outside it and a pane with no worktree each load with
  the file's own folder. With real files in a scratch directory: a symlink in
  the worktree that leads outside loads the real file with the real folder,
  and one that leads inside loads by the link's path with the worktree root.
- **Configuration:** scripts on, non-persistent store, no automatic windows,
  all media needs a user action.
- **User activation tracker:** active right after an input event, inactive
  before any event, once the injected clock passes one second, and after an
  exit has used the activation up; a mouse up after a used-up press stays
  inactive, a plain press is active on release even when held past a second,
  and a new press is active again; a left down, middle down, middle up, left
  up sequence gives one exit, a plain click of either button still gives one,
  and a repeated key down grants nothing while a fresh one grants one.
- **Failure reporting:** a late failure of an earlier revision's load is not
  reported once a new revision is on screen.
- **`FilePreviewClassifier`:** `html`, `HTM` are `.renderedHTML` when the
  rich view is asked for and `.text` when it is not; markdown is still
  `.renderedMarkdown`.
- **`RichViewPaneLayout`:** a single HTML file takes the whole pane; in source
  mode or in a multi-file selection it does not.
- **Markdown policy:** a local `.html` link opens in the pane; other local
  files are still revealed in Finder.

### Live check

In the app started with `scripts/restart.sh`, open a test page in a worktree
that has:

- a relative stylesheet in a parent folder, and a script from a CDN
- a link to another HTML file, a link to a markdown file, a web link and a
  link to a non-document file
- a script that sets `location.href` to a web URL on a timer, with no click
  and then again after one click
- a script that tries to `fetch` a sibling file, and a frame pointing at a
  file outside the worktree

Confirm that the page is styled and its script ran; each link does what the
rules say; the timer navigation does nothing before the click and opens one
tab after it; the fetch fails and the outside frame does not load; the `</>`
button switches to code and back; and an edit to the file reloads the page at
the same scroll position.

## Not in this change

- Find in page (Cmd-F), the Web Inspector, and an "Open in browser" button.
- Reloading when a file the page loads, other than the page itself, changes.
- Rendered HTML in a multi-file selection.
- A per-page switch to turn scripts off.
- Closing the script-load exposure under "Loading another file as a script".
  Two ways would close it, each with a cost:
  - A content rule list that refuses `file:` scripts not named `.js`, `.mjs`
    or `.cjs`, and `file:` loads from dot-named files and folders. Whether
    WebKit applies rule lists to `file:` loads has to be measured first, and
    the list compiles asynchronously before the first load.
  - Serving the page's local files through a read-only URL scheme handler that
    sends `X-Content-Type-Options: nosniff`. That gives the page a bridge into
    TBD that every script can reach, which this design avoids.
