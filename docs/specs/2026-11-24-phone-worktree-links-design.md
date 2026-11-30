# A worktree link opens on a paired phone

TBD's worktree links (`https://cheapsteak.github.io/tbd/open/?worktree=<uuid>[&terminal=<uuid>]`)
open the Mac app through `tbd://`. On a phone, the link page offers a button that opens the same
worktree in the TBD phone app, on a phone that is paired with the laptop that owns it.

The link page hands the worktree to the phone site. The phone site picks the laptop and passes the
request to the app. The app finds the worktree in its list and opens it. Nothing changes on the
laptop, the relay or the daemon.

## User story

As a TBD user who reads a pull request or a chat message on my phone, I want the worktree link in
it to open that worktree in the TBD phone app, so that I can check on the session without finding
it in the list by hand.

## Goals

- On a phone, the link page never tries `tbd://` and offers **Open on this phone**.
- A tap on that button opens the linked worktree in the phone app, and the linked tab when the link
  names one, on any browser where the phone was paired.
- With several paired laptops, the phone finds the laptop that owns the worktree with at most one
  extra tap.
- Where a direct open is impossible (an iPhone Home Screen app, or another app's built-in browser),
  the user gets a copy-and-paste path that still reaches the worktree.
- Every mix of old and new link page, phone site and app either opens the worktree or shows the
  list. None of them shows an error.

## Non-goals

- **Opening on its own.** The link page never moves to the phone site without a tap.
- **Changing the link format.** `tbd link`, the Mac app's Copy Link and the deep-link URL stay as
  they are.
- **Changes on the laptop, the relay, the daemon or the phone protocol number.**
- **Links to anything but a worktree or one of its tabs.**

## Facts the design rests on

- **No phone can open `tbd://`.** Today the link page tries it on every device. iPhone Safari then
  shows an alert saying the address is invalid.
- **The link page cannot see the phone's pairing.** The phone app's keys live in the storage of
  the phone site's origin (`https://tbd-phone.github.io/` by default, or the loader URL set in
  Settings → Phone → Advanced). The link page is served from another origin. It can only send the
  user to the phone site.
- **Each iPhone browser keeps its own storage.** Safari, a Home Screen app and the built-in
  browser of another app (GitHub, Slack, Mail) each have separate storage. A link never opens a
  Home Screen app, and a link tapped inside another app opens a browser that was never paired.
  On Android, Chrome tabs, Custom Tabs and an installed Home Screen app share Chrome's storage.
- **The app already opens a worktree by ID.** A worktree row's ID is its worktree's UUID, and a
  local session's ref carries its tab's `terminalID`
  (`phone/app/src/state/sessionsData.ts`, `routeState.ts`). After New, a `pendingOpen` of the form
  `{ worktreeID }` waits for the row and opens its first session
  (`phone/app/src/state/route.ts`). A restore gives up once the list is complete (`isComplete`).
- **The app's route string belongs to the app.** The phone site stores it in history entries
  unread and never builds one
  ([`2026-11-11-phone-loader-history-design.md`](2026-11-11-phone-loader-history-design.md)).

## 1. The link page on a phone

`docs/open/index.html` gains a phone path. On every other device it behaves as it does today.

- **The phone check.** The page treats a device as a phone when its user agent names `iPhone`,
  `iPad` or `Android`, or names `Macintosh` or `Linux` while `navigator.maxTouchPoints > 1`.
  - `Macintosh` with touch is an iPad asking for desktop sites.
  - `Linux` with touch is an Android tablet asking for desktop sites, whose user agent names
    `X11; Linux` and not `Android`. TBD runs only on macOS, so no Linux device opens `tbd://`,
    and a Linux touchscreen laptop loses nothing by getting the phone path.
  - Apart from the `Linux` case, this is the test `deviceNameFromUserAgent` in
    `phone/loader/links.js` uses. The page copies it, because it cannot load the phone site's
    modules.
- **No `tbd://`.** On a phone the page does not call `location.replace` with the `tbd://` address,
  and it hides the **Open in TBD** button and the Mac install hint.
- **What a phone sees:**
  - the worktree ID, as today;
  - **Open on this phone**, the main button: a plain link, in the same tab, to the hand-off
    address (section 2);
  - **Copy link**, which copies this page's address. When `navigator.clipboard.writeText` fails,
    the page shows the address in a read-only field with its text selected. The page shows and
    selects the field during the tap, because iOS Safari ignores a `focus()` that a tap did not
    start, and hides it again once the clipboard takes the address;
  - one help line: "Paired in the Home Screen app, or in another app's browser? Copy the link,
    open TBD where you paired, then use Open a link… in the laptop menu."
- **Use another phone site.** A fold-out holds one field.
  - It accepts an address that parses as a URL with protocol `https:`, no user name or password,
    no query and no fragment. A path is allowed, because a loader may live under one. The page
    saves the parsed URL's `href` under one `localStorage` key, `tbd-open.phoneSite`.
  - It refuses anything else and says why.
  - With a saved site, the main button shows that site's host name, and a **Use the default** link
    removes the key.
  - With no saved site, or a saved value that no longer passes the check, the button goes to
    `https://tbd-phone.github.io/`.
  - Every read and write of `localStorage` sits in `try`/`catch`. When reading or removing the key
    throws, the page uses the default site and hides the fold-out. When reading works and saving
    throws, the fold-out stays open with the line "This browser won't keep a phone site.", and the
    button keeps the site it had.
  - Only a person typing in the field sets the key, given the condition in section 7. A link cannot
    choose the phone site, so the page is not an open redirect.
- **The worktree and tab rule.** The page keeps today's rule. `worktree` must match
  `^[A-Za-z0-9_-]{1,128}$`, or the page shows its error and offers nothing. A `terminal` that fails
  the same pattern is dropped, and the worktree is kept.

## 2. The hand-off address

The main button links to the phone site with the request in the fragment:

```
<phone site>#open=<worktree>
<phone site>#open=<worktree>&terminal=<tab>
```

- The page builds it with `new URL('#open=…', site)`, so the site's path is kept.
- The fragment never reaches the phone site's host, the same as the pairing link's secret.
- The phone site reads the fragment, without its `#`, as `URLSearchParams`. It acts only when the
  fragment starts with `open=`. `worktree` and `terminal` follow the rule in section 1, and other
  keys are ignored.

## 3. The phone site

All of this lives in `phone/loader/`.

### 3.1 Reading the link

- The phone site reads the hand-off fragment when the page loads and on `hashchange`, through the
  path that takes pairing links today (`takeLinkFromAddress` in `main.js`).
- It removes the fragment from the address with `history.replaceState` at once, before it acts on
  it, as it does for a pairing link.
- A link followed while the app runs adds a history entry, and the browser fires `popstate` for
  it before `hashchange`. The phone site gives that entry the screen of the entry before it, as
  a push of that screen would, and the `route` message for it names that screen. So the app
  stays where the user was while the link is passed on (section 4 of
  [`2026-11-11-phone-loader-history-design.md`](2026-11-11-phone-loader-history-design.md)).
- It keeps the request in memory: the worktree, the tab or null, a request ID (a counter that the
  page load increases for each request), and the laptops already tried. It never writes the
  request to IndexedDB or to a history entry.
- A new request replaces a held one.

### 3.2 A browser that is not paired

When a request is held and the store lists no laptops (none paired, none damaged), the phone site
shows a new screen in place of the pair screen:

- "This browser isn't paired with TBD."
- "Paired in Safari? Open this link in Safari. Paired in the Home Screen app? Copy the link, open
  the app, then use Open a link… in the laptop menu."
- **Copy link**, which copies the phone site's own hand-off address for the request (section 2),
  with the same read-only-field fallback as the link page.
- **Pair this browser**, which opens the pair screen and drops the request.

When the store holds damaged laptops, the Laptops screen shows as today, and the request is kept
for the laptop the user picks.

### 3.3 Choosing the laptop

- **A laptop is showing** (the request came by `hashchange` or by Open a link…): the phone site
  uses that laptop.
- **A fresh start with one laptop:** it uses that laptop, as today.
- **A fresh start with several laptops:** it uses the laptop with the latest `lastConnectedAt`.
  A tie goes to the first in `sortLaptops` order. When no laptop has connected yet, it shows the
  Laptops screen with the line "Pick the laptop that has this worktree", and the pick keeps the
  request.
- **A request by `hashchange` while no laptop shows**, on the Laptops screen, the pair screen or
  the not-paired screen, say: the phone site chooses as on a fresh start, by the rules above and
  section 3.2. So an unpaired browser on the pair screen shows the not-paired screen, and the
  Laptops screen gains the line asking to pick.
- **A request while a pairing is underway**, from the name screen until the paired laptop's
  connection starts: the phone site holds it and leaves the user in the pairing. No laptop has
  been chosen for it, so the laptop paired gets it.

### 3.4 Passing the request to the app

- After an app frame starts and the phone site has sent its first `route` message, the phone site
  sends `{t: 'open', id, worktree, terminal}` (section 5).
- The request ends when:
  - the app answers `opened` or `cancelled`;
  - a new request arrives;
  - the user switches laptops through the strip's menu or the Laptops screen;
  - the user pairs another laptop than the one the request is for, through Pair a laptop or a
    pairing link in Open a link…. A request no laptop has been chosen for yet, such as one that
    came during the pairing or on the Laptops screen's pick, goes to the laptop paired;
  - the user closes the sheet in section 3.5.
- Only an answer ends a request on the app's side. The app's `history` messages do not, because
  the app sends `replace` on its own when an event changes the screen.
- When a frame starts while a request is held (a reload, a new bundle, a retry after "Laptop
  offline"), the phone site sends `open` again after that frame's first `route`.
- The phone site drops an `openResult` whose `id` is not the held request's.

### 3.5 Not on this laptop

When the app answers `missing`, the phone site marks the laptop as tried and draws a sheet over
the frame:

- "No such worktree on <laptop>. It may be archived, or on another laptop."
- One row for each other paired laptop, with online or offline as the strip's menu shows it. A
  tried laptop shows "Not here". A tap switches to that laptop and keeps the request.
- **Close**, which ends the request.

The phone site draws the sheet because it owns the list of laptops, so app code cannot fake which
laptops exist. With no other paired laptop, the sheet shows only the line and **Close**.

The sheet closes the strip's laptop menu when it opens. While the sheet that asks about a URL the
user tapped in the app ("Open link") shows, the missing sheet waits, and shows once that sheet
closes, if the request is still held then.

### 3.6 Open a link…

The strip's laptop menu gains **Open a link…**, next to "Pair a laptop". It opens a paste screen
that accepts:

- a worktree link: an `https:` URL whose query has a `worktree`, as the link page's address does,
  or whose fragment is a hand-off fragment. Both follow the rule in section 1. It becomes a request
  for the laptop that is showing (section 3.3);
- a pairing link, which goes to pairing as a scanned one does today.

Anything else shows "That isn't a TBD link."

## 4. The phone app

All of this lives in `phone/app/src/`.

- **Decoding.** `host.ts` decodes `open` from its known fields and drops a malformed one, as it
  does `route`.
- **A link open.** The message sets a third kind of `pendingOpen`:
  `{ worktreeID, terminalID, link: true, requestID }`. It resolves through the same path as the
  other kinds, so a link behaves like a tap. A new link open replaces a pending one.
- **Matching:**
  - The row for the worktree is placed, and `terminalID` names a local session in that row: open
    that session.
  - The row is placed, and there is no `terminalID`, or it names no session in the row: open the
    row's first session, as after New.
  - The row is placed and lists no session, in the current list (defined below). The phone's
    row data cannot tell a worktree with only shell tabs from one just made whose first session
    has not arrived yet, because the laptop sends no creation state for a row. So the link keeps
    waiting, for 3 seconds at most, and a session that arrives opens as above. When a list that
    arrives later, in a snapshot or a sessions event, still shows the row with no session, or
    the 3 seconds pass with none, as on an idle laptop: stay where the user is and show the toast
    "<name> has no sessions to open". The wait counts from the moment the current list first
    shows the row empty. A channel drop, a newer link, or a tap that cancels the link ends it,
    and the wait starts again when the list is current again.
  - No row once the list is complete and current: stay where the user is. Complete means
    `isComplete`, as for a restore. Current means the list came from the latest connection: a
    sessions subscribe has answered since the last channel up, and every event its replay
    carries has arrived, an event this build cannot read included. A list kept from before a
    channel drop never settles a link as missing, because the laptop may have made the worktree
    while the phone was away.
- **The answer.** The app sends `{t: 'openResult', id, result}` once for each link open: `opened`
  for the first three cases, `missing` for the last, and `cancelled` as described below. `id`
  echoes the request's.
- **History.** An open from the list is a `push` by the existing rules, so Back returns to the
  list. The app's history rules do not change. The one new rule is the phone site's: the entry a
  link followed under a running app adds takes the screen of the entry before it (section 3.1).
- **A tap wins.** A navigation the user makes clears `pendingOpen`, as today. When that clears a
  link open, the app answers `cancelled`, so a later frame restart does not send the request again.
  A new link open that replaces a pending one also answers `cancelled` for the one it replaces.

## 5. The port messages

From the phone site to the app:

- `{t: 'open', id, worktree, terminal}`

From the app to the phone site:

- `{t: 'openResult', id, result}`

The fields:

- **`id`** – a non-negative safe integer. It ties an answer to its request.
- **`worktree`** – a string matching `^[A-Za-z0-9_-]{1,128}$`.
- **`terminal`** – a string matching the same pattern, or `null`.
- **`result`** – `'opened'`, `'missing'` or `'cancelled'`.

Each end rebuilds a message from these fields and drops anything else, as `appPortMessage` in
`phone/loader/frame.js` and `host.ts` do today. A message with a field outside its rule is
dropped whole.

## 6. Version mixes

- **New link page, old phone site.** The old site ignores the fragment and shows the list.
- **New phone site, old app** (a laptop not yet updated with `tbd update`). The app ignores
  `open` and never answers, so the user sees the list. The request stays held, and a re-sent
  `open` after a frame restart is ignored too.
- **New app, old phone site.** The app never gets `open`, and nothing else changes.

`tbdHost.protocol` stays `1`, for the reason the history spec gives: old apps check for exactly
`1`.

## 7. Safety

- **A link only chooses a screen.** It can do nothing a tap on a row cannot do: no input to a
  session, no create, no change on the laptop. Opening a session this way has the same effects as
  a tap.
- **Strict checks at every hop.** The link page, the phone site and the app each check the IDs
  against the pattern, and the app also checks them against its own list.
- **Nothing reaches a server, nothing is stored.** The request travels in the fragment and lives
  in memory. The one stored value is the link page's `tbd-open.phoneSite`.
- **Only a person typing sets the phone site, while no untrusted script shares the origin.** The
  link page writes `tbd-open.phoneSite` only from its own field. Any script running on
  `https://cheapsteak.github.io` can write it too: every GitHub Pages site of that account shares
  that one origin, and so its `localStorage`. So the claim holds only while no untrusted script
  runs on any of those sites. One that did could point the phone button at any `https://`
  address.
- **No HTML from input.** The new screens and the sheet build their text with text nodes, as the
  phone site's `h()` helper does.
- **Review.** Changes to `phone/loader/` already need code-owner review.

## 8. Flag and rollout

There is no new flag. Phone control is already off by default (`phone_control_enabled`). This work
adds a button, a menu item, a paste screen and a link format, all started by a user's tap. Nothing
runs on its own, nothing is deleted, and nothing on the Mac moves.

Rollout follows each part's own path, in any order (section 6):

- The link page goes live on merge to `main` (GitHub Pages builds from `main:/docs`).
- The phone site goes live through `.github/workflows/phone-loader-deploy.yml`.
- The app reaches each laptop with `tbd update`.

## 9. Leftovers

The only new stored item is the link page's `tbd-open.phoneSite` key, one short value in one
browser. The user sets it and clears it with **Use the default**. Nothing new lives on disk, on the
laptop or on the relay, so no reconciler is needed.

## 10. Tests

- **The link page.** It has no tests today. The phone e2e suite gains a spec that serves
  `docs/open/index.html` on its iPhone (WebKit) and Pixel (Chromium) projects and on one desktop
  Chromium profile. It checks, through the page's `[tbd-open]` console lines and the DOM:
  - a phone shows **Open on this phone** and never logs the `tbd://` redirect;
  - a desktop still logs it and shows **Open in TBD**;
  - the hand-off address, with and without `terminal`, and a bad `terminal` dropped;
  - a saved site used, a bad one refused, **Use the default** clearing it;
  - storage that throws leaves a working page on the default site, and storage that reads but
    will not save keeps the fold-out open with its reason;
  - Copy link shows its field selected during the tap, and hides it once the clipboard takes the
    address;
  - on the desktop profile, a Mac or Linux user agent with touch gets the phone path, and without
    touch keeps the desktop path.
- **The phone site.** Unit tests for the hand-off and paste parsers, and for the entry a link
  followed under a running app adds: it takes the screen of the entry before it. Unit tests for a
  request by `hashchange` on the pair screen (the not-paired screen follows), on the Laptops
  screen (the line asking to pick follows) and on the name screen (it waits), and for the
  missing sheet closing the strip's menu and waiting for the "Open link" sheet. Playwright cases:
  - a fresh start with a hand-off fragment, one laptop: the app receives `open`;
  - a fragment that arrives by `hashchange` while a laptop shows;
  - the fragment leaves the address before the request is acted on;
  - the not-paired screen and its Copy link;
  - several laptops: the latest connected is chosen; with none connected, the Laptops screen
    shows the line and the pick keeps the request;
  - `missing`, then the sheet, then a switch, then `open` sent again to the new laptop;
  - each end condition in section 3.4, pairing another laptop among them, and an app `replace`
    that leaves the request held;
  - Open a link… with a worktree link, a pairing link and junk.
- **The app.** Unit tests for each matching case in section 4, a row with no session that waits
  and then opens the session that comes, settles on a later list, or settles once its wait runs
  out with no event; that wait ending with a cancel, a newer link or a channel drop; a replay
  that ends on an event this build cannot read; a user tap that clears the link open and answers
  `cancelled`; a second link open that cancels the first; and `host.ts` dropping a malformed
  `open`.

## 11. Docs

`docs/phone-control.md` gains a section, "Open a worktree link on your phone", covering the
button, Copy link and Open a link…, and the iPhone storage rule in plain words.

## Rejected alternatives

- **The laptop finds the worktree.** A new protocol message would ask the daemon who owns a
  worktree. It needs Swift and protocol changes, and the app already holds the list.
- **The phone site builds the app's route.** It would skip the `open` message, but the route
  string belongs to the app, and the history design forbids the phone site from reading or making
  one.
- **Going to the phone site on its own.** The link page cannot know whether the browser is paired,
  so an unpaired browser would land on pairing with no word of why.
- **Remembering "always open on this phone".** It saves one tap and brings back the unpaired
  landing for every browser that once said yes.
- **Checking every paired laptop.** The phone site would open a channel to each online laptop. It
  costs several handshakes for a case one tap covers.
- **The link names the laptop.** `tbd link` would add a laptop ID, so every public pull request
  body would carry a stable ID for the author's machine.
- **The link names the phone site.** `tbd link` would add the loader address, but then anyone could
  craft a link that points the button at any site.
- **Reading the clipboard when the Home Screen app opens.** It saves the paste, but iOS asks
  "Allow Paste" every time.
