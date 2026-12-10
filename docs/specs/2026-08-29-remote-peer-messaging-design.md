# Remote peer messaging

**Date:** 2026-08-29
**Status:** Approved, built.
**Depends on:** [`docs/remote-provider-contract.md`](../remote-provider-contract.md)
(capability negotiation, the Session object, and the `events` verb this design's
verb is modelled on), [`docs/cross-session-messaging.md`](../cross-session-messaging.md)
(what a peer is, the peer registry, and TBD's existing ownership of it),
[`docs/research/2026-08-29-cross-machine-messaging/findings.md`](../research/2026-08-29-cross-machine-messaging/findings.md)
(the reverse-engineered channel this builds on).

## Summary

Claude Code sessions on one machine address each other by name. A session on a
remote host cannot be reached at all: the only ways to reach one are the
provider's `send` verb, which types bytes into a pane and carries no attribution
and no reply path, or an out-of-band mailbox like a GitHub issue. Both cost a
human action per round trip.

This makes a remote session addressable by the *same* mechanism as a local one,
reusing Claude Code's socket channel rather than inventing a protocol. It is
specified on TBD's generic remote-provider contract, so any provider can
implement it.

The shape in one line: TBD publishes a **shadow peer** on the laptop for each
remote session, backed by a real process holding a real socket, and carries
frames to and from the far side over one new duplex provider stream.

## Vocabulary

[`docs/cross-session-messaging.md`](../cross-session-messaging.md) defines a
**peer**: one live Claude Code session another session can address by name —
mechanically, a registry record plus a socket that answers a connect. This
design adds three terms and no new concepts.

- **Shadow peer** — a peer standing in for a session on another machine. It
  satisfies the same membership test as any other peer: a record in
  `~/.claude/sessions/` and a socket that answers. Its three artifacts are a
  helper process, that process's socket, and that process's record.
- **Peer link** — the `messages` stream to one provider. Every shadow peer for
  that provider rides it, and its state gates all of them.
- **Origin** — the machine a shadow peer stands for, and the namespace its names
  live in on the far side.

## What was measured

Four probe records were published on a live registry (Claude Code 2.1.251,
macOS) and driven with `ListAgents`. The design rests on these four facts; each
was observed, not inferred.

- **A helper process that owns its own socket is a fully functional peer.** A
  record filed under a live non-Claude pid that genuinely owned its socket
  survived reaping, listed as an ordinary peer, and received a real
  `SendMessage` in the frame shape `findings.md` documents. The peer-credential
  check passes legitimately, so this design depends on no unexplained behavior.
- **The reaper deletes records whose pid is dead.** A record filed under a dead
  pid was gone after one `ListAgents`.
- **The reaper checks pid liveness and nothing else.** A record with a
  deliberately wrong `procStart` under a live pid survived and listed. So a
  recycled pid produces a permanent ghost, and Claude Code's reaper cannot be
  the whole cleanup story.
- **An unknown key makes a record invisible.** A record carrying an extra
  `tbdShadow` key was absent from every listing while surviving on disk;
  removing that one key made it list immediately. **A shadow peer's record
  therefore carries no field Claude Code does not already define**, and TBD
  cannot mark its own records from the inside.

A later census over 84 live records added two facts the first pass missed, both
recorded in `findings.md`. The record's real key set is wider than the sample
that shaped this design — `nameSince` is on every record, `updatedAt` and
`statusUpdatedAt` on nearly all — and **each peer carries a third durable
artifact**, a `<pid>.<sha256(messagingSocketPath)>.key` token file, almost
certainly the start token behind the recycled-pid refusal.

A shadow peer publishes no token file and delivers fine without one — but that
result should be read at its real strength, which is weaker than "measured".
Across a live registry, **83 of 84 records had a paired key file; the single
exception was a stand-in of our own construction.** So the keyless path is not a
supported path we exercised, it is an unexercised one, and what it rests on is
the absence of a check rather than a documented tolerance.

The exposure is therefore not only that a future Claude Code might begin
requiring a token. It is that if the recycled-pid refusal is keyed off this
token, the keyless path works right up until the first pid collision — and a pid
collision is precisely what the reconciler below exists to reclaim. **The two
mitigations are not independent**, which is the reason to treat this as the
sharpest depend-on-internals risk in the design rather than one hedged item among
several. The pinned shape test is what would catch a change here.

The key files are mode 0600 where the records are 0644, so whatever writes them
treats the token as a secret and the record as public. Any future requirement to
mint one has to preserve that asymmetry.

Incidental, and the reason for the socket sweep below: `/tmp/cc-socks` held 92
socket files against roughly 80 records. Nothing unlinks a dead one — the same
shape as the ~7,100 orphaned tmux sockets recorded in `CLAUDE.md`.

## Who owns what

**TBD's daemon owns the local half. The provider owns the mirror-image job on
its own machine.** Each machine's registry belongs to whoever lives on it, which
is also the only party that can answer honestly whether a peer is reachable
right now.

**The laptop dials, in both directions.** A remote host is reachable; a laptop
behind a VPN is not addressable. One laptop-initiated peer link carries both
flows, and the remote never initiates. This is a requirement on the provider,
not an implementation choice left to it.

## Contract change

Two additions, both additive within contract major 2 and needing no major bump:
a new capability-gated verb, and a new optional field on the Session object.

### The `messages` verb (capability `messages`)

`<exec> messages` — a duplex NDJSON stream, **one per provider**, unbounded.
Stdin carries frames from TBD; stdout carries frames to TBD. It is `events`
shaped, for the reason `events` gives: aggregate, small, shared traffic gets one
connection per provider, while a per-session channel like `attach` exists only
because an interactive byte stream cannot be multiplexed. Message traffic is
aggregate.

Line kinds on the stream, in both directions unless noted:

- `hello` — first line TBD writes, declaring the origin label and the protocol
  it will speak. The provider answers with its own `hello`.
- `peer` — announces or updates one addressable session on the sender's side:
  its handle, display name, status, peer protocol, and — from the provider —
  the id of the session it announces. Idempotent and complete, never a partial
  diff, following the `events` rule for `session`. The session id is the `id`
  the Session object already carries, reused rather than reinvented, and it is
  what TBD joins the announcement to its own worktree row for that session (see
  Addressing and naming). It is **required provider → TBD**, because a peer TBD
  cannot join is a peer it cannot name or place, and **not required** the other
  way, where the handle is the provider's key and the name is TBD's to compose.
- `peer-gone` — that handle is no longer addressable.
- `message` — one frame for delivery, addressed by handle, and carrying an id
  the sender mints for it. The id is diagnostic only — see Failure semantics.
- `peer-inventory` — periodic, provider to TBD only: the handles the provider
  currently publishes on its side. TBD diffs it against what it asked for and
  surfaces the difference. This is what makes the far half's hygiene observable.
  It is named for what a provider sees rather than for TBD's internal term:
  "shadow peer" is this design's vocabulary, and the contract a third party
  implements should not have to learn it.
- `ping` — keepalive, as on `events`.

The stream is a registry-sync protocol, not only a message pipe: the `peer` and
`peer-gone` lines are how each side learns what the other can address.

**Ordering.** A `message` naming a handle the receiver has not been told about
is dropped and logged. Senders announce before they address.

**Silence limit: `ping` every 10 seconds, dead at 30.** The same 1:3 ratio the
`events` stream uses, at a third of its magnitude. The cost of stale state on
`events` is a stale badge; here it is a session sending into a void, so
detection latency is what bounds how long a shadow peer can lie about being
reachable. That makes this number the design's main honesty knob, and it is
stated here rather than left to the implementer: a provider needs a figure it
can conform to.

No wake handling is specified, and none is needed: the silence watchdog compares
wall-clock `Date`s and sleeps on a `ContinuousClock`, which counts time across
system sleep, so the first tick after wake already finds a dead stream and
replaces it. `NSWorkspace` notifications are unavailable to the daemon in any
case — it is `dispatchMain()` with no AppKit run loop.

### `peer_messaging` on the Session object (optional, no capability)

An optional object on the Session object, following the `pending_question`
precedent: optional, ungated, absent means no.

```json
"peer_messaging": {"protocol": 1}
```

It carries the peer protocol number, not a boolean, and a provider **MUST**
source it from the remote session's own registry row rather than assert it. That
row's existence already encodes both a new-enough CLI and the absence of the
messaging killswitches, which cannot be inferred any other way. A session
running a different agent, a shell, or a Claude Code with messaging inactive
simply has no row, so the field is absent.

The field is a declaration in the inventory, not a gate. What causes TBD to
shadow one of a provider's sessions is the `peer` line that announces it on the
`messages` stream: the `session` id on that line joining to a worktree row TBD
has, and the `protocol` on that line matching the one this build speaks. The
two line kinds that declare a protocol — `hello` and `peer` — are dropped and
logged when their number differs from it. A `message`
declares none: it rides a link whose `hello` matched, addressed to a handle a
matching `peer` line announced. Claude Code's own `msgV` is a frame internal
that stays inside `content` and is never compared against this protocol.

## The local roster

The `peer` and `peer-gone` lines TBD writes are produced by a **roster watcher**
over the host registry at `~/.claude/sessions`. It is a small subsystem with its
own failure modes, and it is named here because the outbound half of this design
is otherwise ownerless.

- It watches the host directory, which TBD already makes whole across profiles by
  symlinking each profile's `sessions` into it. That unification is best-effort:
  a profile whose seeding failed keeps a private registry, so its sessions are
  absent from the roster. A partial roster is a correct roster of what TBD can
  see, and is reported rather than treated as an error.
- It admits **only TBD-spawned sessions**, and announces each one only on the
  peer links whose remote session resolves to the same repository. The two
  scoping rules from Trust are enforced here, at the point of announcement,
  rather than anywhere downstream.
- **A provider hosts sessions in several repositories, and that set moves.** A
  roster registration is per repository, so the bridge keeps one registration per
  repository a provider currently has lanes in, and reconciles that set on a tick
  — nothing notifies it when a lane appears or retires. Scope is therefore
  eventually correct rather than instantaneously so, which is the right trade for
  a set that changes at human speed.
- A session appearing, exiting, or changing status produces a `peer` or
  `peer-gone` line on each link that carries it. A session that exits while a
  link is down needs no catch-up: the far side unlinks every shadow when the
  stream ends, and the next `hello` re-announces the roster from scratch, the way
  `events` resyncs with a snapshot rather than a cursor.

## Addressing and naming

Names are the whole identity of a shadow peer. The terminal join that resolves
ambiguity for local peers is unavailable: a shadow has no local terminal, and it
**MUST NOT** carry a `tmux` field. Remote coordinates would be actively harmful,
because the far host's tmux server is also called `main` and also has a pane
`%388`, so the row would look joinable against local panes and join to the wrong
terminal. A record with no `tmux` key lists correctly — measured.

**Forward, a remote session seen locally: `<provider>:<worktree display name>`.**
The display name is TBD's own, read off the worktree row TBD adopted that remote
session into, and the `peer` line's session id is what finds the row: it is the
provider's session id, which is what TBD stored as that row's
`providerSessionID` when it adopted the session. So the join is an index probe
on an identity both sides already hold, not a search, and nothing the provider
asserts on the line composes the name. The same row supplies the shadow's `cwd`,
which is the other half a shadow cannot be published without: the path the
session runs at on the far host resolves to nothing here, and a surface
filtering on the directory existing would drop the row.

The contract makes this unique by construction — a session that resolves to a
registered repository gets exactly one worktree row, and no session may take
another's row by claiming its id — so the only collision is a display name the
user reused across two remote worktrees. That collision is a refusal naming the
`[ref]`, never a misdelivery, so it costs one round trip.

**When the join fails, nothing is published.** Two lines fail it: one carrying no
session id at all, and one whose session id names no row TBD adopted. Both leave
TBD without either half of a site, and it may invent neither — a made-up display
name is an identity peers would go on to address, and a made-up `cwd` is a
directory that does not exist. So the handle is counted as unmirrored and
surfaced (`tbd peer list` shows it, per Reclamation and detection) rather than
swallowed, because a feature that silently does nothing is the failure this
contract's users have been bitten by before. Nothing retries on a timer and
nothing needs to: a `peer` line is complete and idempotent, one is written
whenever anything about that session changes, and the whole roster is
re-announced after the next `hello` — so a session TBD adopts later is published
on the next line for it.

**Reverse, a local session seen remotely: `<origin>:<display name> <terminal short id>`.**
Here collisions are the norm rather than the exception: several Claude terminals
in one worktree all carry the worktree display name. The terminal discriminator
is therefore **always present**, never added on collision — a name that changes
when some other session appears is worse than one that occasionally needs a ref.
The discriminator is the first eight characters of the terminal row's id, as
`tbd terminal list` prints it (e.g. `laptop:useful-swallow 5A1B2C3D`), so the
terminal a name refers to can be found on the origin machine by reading that
listing; no command takes the short form as an argument. It is deliberately not
a transport coordinate: a holder-backed terminal has no tmux pane, and a name
built from one would collide across every holder tab in a worktree. It would also
bring a tmux terminal woken from a park back under a new name: a wake always
withdraws the old handle and announces a new one, because the resumed session is
a new process on a new socket, and the wake gives the terminal a new pane. With
the terminal id the re-announced peer keeps the name remote agents already
address it by. Eight hex characters are 32 bits
of a random UUID, and two names collide only when that prefix matches between
terminals that also share an origin and a display name, so the prefix is kept
short enough to read aloud rather than widened against a collision that
practically does not occur.

The origin label is the sanitized local host name. It only has to be stable and
distinct between the machines bridging to one host, which is what the
multi-tenancy rule below needs it for.

**Addresses are names; a pid is an implementation detail of the local
transport.** A socket path embeds the pid of the process holding it, and a pid
does not survive the session it names — a respawned session keeps its peer name
and gets a new pid, leaving the old socket on disk as a dead file. Anything that
hands a pid across the boundary, or caches one, inherits that staleness.

This is why no pid and no socket path ever appears on the wire, in either
direction, and why the handle table resolves inbound frames rather than any
address the far side supplies. The far side never learns an address it could
hold past its lifetime, so it cannot hold a stale one. A handle is meaningful
only to the side that minted it and only while that side still has it in the
table; a handle for a session that has gone resolves to nothing rather than to
whatever now occupies its pid.

**Origins must be namespaced, and TBD does the namespacing.** A remote host is
multi-tenant: two laptops bridging to it would otherwise publish colliding names
for sessions on different machines belonging to different people, and a
collision there is a misdelivery rather than a display glitch.

TBD composes the whole name — origin, display name, and terminal short id — and sends it on
the `peer` line. The provider **MUST** publish that name verbatim, **MUST NOT**
prefix or otherwise modify it, and **MUST NOT** publish two peers under one
name. Putting the composition on TBD's side rather than the provider's is
deliberate: the naming rules above are TBD's, a provider would have to
reimplement them to construct the same string, and "use this string" is an
obligation a third party can be checked against, where "construct a name
correctly" is not.

Refs are minted by Claude Code per record, so a daemon restart republishes
shadows with fresh refs and peers that had settled into bare-name addressing hit
one ref round trip. Unavoidable, and harmless while names are stable.

## Trust

The local socket's only authority is filesystem ownership. A bridge extends that
trust across a network hop, so two properties are structural rather than
advisory.

**Raw socket paths never travel on the wire, in either direction.** The frame's
routing field is a path, and delivery means writing to that path — so a wire
that carries paths lets the far side name any socket in `/tmp/cc-socks`,
including a personal non-TBD session or one on a profile logged into a different
Anthropic account. Instead TBD mints an opaque handle per shadow peer and keeps
the handle-to-socket table privately. Inbound frames are delivered only by
looking a handle up in that table, so a frame can only ever reach a session TBD
chose to mirror; a handle that is not in the table resolves to nothing. Outbound
frames have their `from` rewritten to a handle before they leave, so the far
side never learns a real path either.

**Attribution is stamped locally, never forwarded.** The
`<cross-session-message>` wrapper is composed by the *sender's* client and
travels inside the message content, so a remote peer controls `from-name` and
`from-mode` outright — it could name itself as one of your local sessions and
claim whichever class satisfies the inbound policy. TBD **MUST** replace the
whole opening tag: the name with the shadow peer's own namespaced name, and the
mode with the class TBD grants. Whatever mode the remote frame claims is
discarded with the rest of its tag. Message *content* passes byte-verbatim; only
attribution is rewritten.

**The granted class is the receiving session's own.** Claude Code 2.1.300
accepts exactly two `from-mode` values, `bypass` and `prompting`; any other
value fails the envelope parse and the message counts as attesting no mode.
Its inbound policy then compares the attested class with the receiver's: equal
classes deliver, unequal ones are held as a mismatch, and a message attesting
no mode is held when the receiver bypasses permission prompts. Every hold waits
for a human to approve it in the receiving session. So TBD stamps `bypass` into
a session that skips permissions and `prompting` into one that prompts — the
one value each receiver delivers without a click — and never any other value.
The repository's `[remote_sessions] peer_messaging = true` is the trust grant
this rests on: an inbound frame is stamped only when it comes from a shadow TBD
published, and TBD publishes shadows only for repositories with the switch on.

TBD learns the receiver's class from its own spawn command, the one fact about
the session's mode TBD wrote itself. TBD's skip-permissions setting decides
whether a Claude session it spawns carries `--dangerously-skip-permissions`
([`2026-12-09-claude-skip-permissions-toggle-design.md`](2026-12-09-claude-skip-permissions-toggle-design.md)),
so the roster stamps every session it announces with the class the setting's
current value gives: `bypass` while it is on, which is the default, and
`prompting` while it is off. A session started before the setting changed keeps
its old class until it restarts, so its stamp mismatches and its messages are
held, the same failure as a drifted mode below. Claude Code's peer registry record carries no
permission field, and reading the rendered screen is ruled out. A receiver whose
class TBD cannot vouch for is stamped `prompting`: a prompting receiver
delivers it, and a bypass receiver holds it for approval — late, never wrong.
TBD never stamps `bypass` without evidence that the receiver bypasses. A guess
that has drifted fails the same way: a session the user moved out of bypass
mode mid-session holds a `bypass`-stamped message as a mismatch, and neither
value can make a receiver of the other class deliver unprompted.

**Mirroring outward is scoped three times.** Only TBD-spawned sessions are
mirrored to a remote host — never a plain-terminal session, never another
profile's. A session is mirrored only to a host whose remote session resolves
to the same repository, so a remote lane in one project cannot reach local
sessions in another. And it is mirrored only when that repository has peer
messaging switched on in its `tbd.toml` (see The per-repository switch). A remote session that resolves to no registered repository has no
worktree row under the existing contract and is therefore never bridged.

**Every message is scoped to one repository, in both directions.** One stream
carries a provider's traffic for every repository with the switch on, so a
handle that resolves proves only that TBD announced it, not that sender and
addressee share a project. TBD therefore records the repository on both halves
of the table — a shadow takes it from the worktree row its remote session
sited to, a local session from the roster link it was announced on — and
delivers a message only when the two are the same. An inbound frame from a
remote lane in one project to a local session in another is dropped and
counted, and so is an outbound frame from a local session to a remote lane in
another project. A shadow or local session with no repository on record
exchanges nothing; unknown never matches. A local session is announced under
exactly one repository, since its worktree belongs to one and the roster scopes
each session to that repository's link.

One asymmetry is on the record because it cannot be engineered away.
`~/.claude/sessions` is a single per-user directory with no notion of project,
and every local session reads all of it. So TBD controls which local sessions a
remote host can *reach*, and which remote lanes a local session's messages
*reach*, but not which local sessions *see* a shadow peer: a session in one
project will list remote peers from another, and a message it sends one is
dropped rather than delivered.

Remote message content remains untrusted teammate input, exactly as local peer
content already is. The namespaced stamp is what stops it impersonating a local
teammate; it is not a claim that the content is safe.

## Failure semantics

**Clean failure, no buffering, anywhere.** If the link is down the send fails,
exactly as messaging a session that has exited fails. No mailbox, no
store-and-forward, no acks. A queue would deliver an instruction hours later to
a session that has moved on, and would grow an ack layer the local channel does
not have.

**Link-down means the listener is closed and unlinked, not that it stops
answering.** The protocol is connect-write-close with no handshake, so while the
listener exists and has room in its accept queue a bound socket reports success
to the sender and there is no way to decline a frame. ECONNREFUSED is what makes
a sender see the same failure as a dead local session and what makes the
`ListAgents` probe delist the row. Both halves **MUST** close and unlink on link
loss.

**A saturated listener refuses, and that frame is dropped.** On darwin the
accept queue's limit is exactly the backlog passed to `listen(2)`, and a
`connect()` that arrives with the queue full returns ECONNREFUSED immediately
rather than blocking (measured). So a peer that is momentarily behind loses the
frame aimed at it, indistinguishably from a peer that is gone. That is accepted:
it is the same clean, unbuffered failure this section already specifies, and a
retry layer would be the mailbox this design rejects.

**The in-flight window is accepted, not solved.** A frame accepted by a shadow
socket whose link dies before handoff is lost after the sender saw success. The
local channel has a narrower version of the same window; here it spans the WAN
hop. This is stated so it is recognised as designed behavior rather than
diagnosed later as a bug.

**Frames are size-capped at 512 KB.** The daemon's pipe reader discards an
un-newlined buffer past 1MB — reporting the first such discard per reader and
every one after that silently — so the cap sits below the size at which loss
stops being reported. An oversized frame is dropped and counted rather than
truncated. Stdin writes to the provider are
non-blocking, and a frame larger than the pipe buffer is written by a bounded
refill loop rather than a single call: a partial transfer is *guaranteed* above
`PIPE_BUF`, so treating one as a desync would tear the link down on every large
message. Nothing that would block parks the caller — the loop sleeps on the
injected clock against a bounded budget, and a frame that never makes progress is
dropped and counted with the link left up. A genuinely short write, where some
bytes crossed and the rest cannot, stays fatal: NDJSON cannot retract half a
line.

Loss is unreported to the sender in every case above, because the channel has no
reply path. Every drop is logged and counted, and the counts surface in
`tbd peer list`.

**Every `message` carries a correlation id, and it is diagnostic only — never an
acknowledgement.** Counts say how much was lost; they cannot say *which* frame,
and with no reply path a drop at the far end is invisible from this one. So the
sending side mints an id per frame and both sides log it, which is what lets one
frame be named identically in both logs and a drop be attributed to a side
rather than left as two unrelated tallies. It buys nothing else, and is not a
first step toward anything else: nothing travels back, nothing is retried,
nothing is deduplicated, and no side ever reports what it did with a frame. The
clean-failure rule above is unchanged — a send on a down link still fails, and a
frame lost in the in-flight window is still lost after the sender saw success. An
id makes that window legible afterward; it does not narrow it. Store-and-forward
and acks are rejected below and stay rejected.

The id belongs to the hop, not to the message it carries: Claude Code's own
`msg_id` rides inside `content`, composed by the delivering side, and is never
read or required here. Correlating the hop therefore works even for content TBD
does not look into.

## Shadow peer lifecycle

One helper process per shadow peer, holding one socket, publishing one record
under its own real pid in the local `darwin` domain.

This is forced rather than preferred. The record's pid is parsed from its
*filename*, so one process cannot publish several valid records; and a record
under a pid that does not own its socket would depend on behavior nobody has
explained. The measured alternative — a foreign `pidDomain` so Claude Code never
reaps — opts out of the only garbage collector that exists, in exactly the
scenarios where TBD is not running to collect.

Required behaviors:

- **The record carries no field Claude Code does not define.** Measured: one
  unknown key makes the record invisible while leaving it on disk. A shadow's
  socket therefore follows the same convention as any other peer's, and TBD
  identifies its own shadows **only** from its own durable bookkeeping — never
  from a marker inside the record, and never by inspecting a path. That
  bookkeeping must survive a daemon restart, because a shadow whose row is lost
  is a shadow nothing can recognise.
- **`peerFeatures` advertises only what the bridge actually carries**, which for
  v1 is nothing, so the list is empty. A feature echoed from the far side that
  the bridge does not forward — idle notification, say — would silently never
  fire. An empty list was measured to list correctly, against a control record
  differing only in carrying one feature: both appeared. So honesty here costs
  nothing.
- **The helper is the single writer of its own record**, taking control frames
  from the daemon over its stdin, and rewrites atomically by rename. A record
  published once and never updated shows a frozen status forever; status follows
  the remote `agent_state`.
- **The helper exits when its stdin closes.** The kernel closes that fd even
  when the daemon is `SIGKILL`ed, so a dead daemon means dead helpers within
  milliseconds.
- **On exit the helper unlinks its own record and socket.** Claude Code's reaper
  is the backstop for unclean exits, not the mechanism.
- **Helpers carry distinctive argv** so `ps` reads sanely and no pattern-kill
  takes out a sibling.
- **An unrecognised `status` value is safe but invisible.** Measured: a record
  with `status: "unknown"` lists, and renders exactly as one omitting `status`
  does — the value is dropped from the row, not the row from the listing.
  Against an `idle` control that rendered its status, that isolates the
  behavior. So a shadow whose remote status has no local equivalent loses the
  status display and nothing else.
- **`cwd` names a directory that exists locally** — the **repository's** local
  path, verified to exist. Not the worktree row's own path: a remote lane's
  `localPath` is the synthetic `remote://` URI, so there is no local directory on
  the row itself. A remote path resolves to nothing here, and a surface that
  filters on the directory existing would drop the shadow.
- **`version` is omitted rather than fabricated.** The contract carries no agent
  version for a remote session, so the honest options were to invent one or
  leave it out. An omission fails loudly and early; an invented version is a
  quiet wrongness that would survive unnoticed in the field.

## Reclamation and detection

Per the reconciler doctrine, this feature's durable resources — a record, a
socket, and a process — get a named owner: **`ShadowPeerReconciler`**, running at
daemon startup and on its own tick. `OrphanGC`'s hourly cadence is too slow for
registry hygiene, so this does not fold into it even if it reuses its collector
shape. Its tick takes an injected clock.

It reclaims, against a durable whitelist of artifacts TBD's own bookkeeping
recorded:

- helper processes with no bridged session behind them
- shadow records with no live helper, including the **recycled-pid ghost** that
  Claude Code's reaper provably will not collect
- socket files TBD created, at a pid that no longer exists, that refuse a
  connect
- records TBD published under a previous daemon generation

It **MUST NOT** reclaim by inference — never "any socket with nothing
listening", which races a real session between `bind()` and `listen()`.

One window is therefore uncovered, and it is inherent to the shape of the
resource rather than an oversight. Both durable artifacts are named after the
helper's pid, which does not exist until the process does, so there is no key to
file a whitelist row under ahead of the spawn: "write the intent down first" is
unavailable here. The row goes down as early as it can — the instant the spawn
returns, ahead of the guards that decide whether the helper is installed at all
— but the helper binds its socket and publishes its record the moment it starts,
so between those two points the artifacts exist and the whitelist does not know
them.

Reaching that window takes a double failure, because the helper is the first
line of defence and covers the daemon dying on its own: the kernel closes the
helper's stdin when the daemon's pipe goes, and it unlinks its record and socket
on the way out. What is needed is the daemon dying *and* the helper being unable
to clean up after itself — host power loss, or something `SIGKILL`ing the helper
out from under it. What survives that is a record and a socket with no whitelist
row, and nothing can recognise them afterwards: a shadow's record is
indistinguishable from any other session's by construction, since TBD puts no
marker inside one, which is the reason the whitelist exists at all. The field
check that would surface it happening is that no ghost record outlives its
daemon.

**A refused connect is not proof that a socket is unowned, so the pid gates the
unlink.** Since a saturated listener refuses exactly as an empty path does, the
connect cannot distinguish "TBD's dead helper left this file" from "a live
session is behind it and busy". The pid can: a Claude Code session and TBD's
helper each bind exactly one socket, named after their own pid, so the only
process that may legitimately be listening at `<pid>.sock` is the one holding
that pid. Three rules follow, and they are what the reconciler implements:

- Once the recorded pid is provably gone the socket is probed, whoever wrote the
  record beside it, and unlinked if the connect refuses. A record left behind by
  a pid's later owner says who wrote that file; it says nothing about a socket
  whose only possible listener has since exited, so it must not stop the probe —
  answering "foreign" there would retire the row and strand the socket with
  nothing left able to recognise it.
- A socket at a pid that is alive but is not TBD's helper is never probed. Its
  row is **deferred**, not retired — the row is the only record naming that
  file, so the sweep that finds the pid gone is what reclaims it.
- A socket at a **live** pid whose sibling record carries a session id TBD never
  published is never touched at all, and its row retires: that record is proof
  the pid was recycled and that the socket belongs to the live session that
  wrote it, so nothing of TBD's remains for the row to name.

Retrying the probe is not a substitute for the pid gate. It narrows the window
in which a busy listener looks empty and cannot close it, and a listener whose
accept loop is wedged refuses every attempt for as long as it lives.

Detection is the half that has historically been missing: every unbounded leak
in this repo's history went unnoticed because nothing counted it. So each sweep
logs a reclaimed count as an `os.Logger` info line, durable where signposts are
not, and `tbd peer list` makes the state answerable in one command.

### `tbd peer list`

Lists **every** peer TBD can see — peer means any addressable session, local or
remote, so a command under that name that showed only shadows would misname
itself. Each row carries the peer's name, whether it is a local session or a
shadow peer, the worktree and terminal behind a local one, the provider session
and link state behind a shadow, and any orphan the sweep found.

**It cannot show the `[ref]`.** Claude Code mints a ref per live record and
stores it nowhere — a census over 84 records found no key carrying it — so no
reader of the registry can produce one. The row carries the session id, which is
on disk, and the listing says where refs actually come from. An always-empty ref
column would read as "this peer has no ref", which is false for every row.

This replaces a manual join: pull `tbd worktree list --json`, pull
`tbd terminal list`, and match rows by hand to work out which row is which lane.
The command does that join. It joins a record to its terminal by the Claude
session id TBD captured through the `SessionStart` hook, and falls back to the
record's `cwd` and tmux pane when none was captured. A holder-backed session has
no pane, so it joins only once its session id is recorded; until then it lists
as `external`.

**The TBD skill points sessions at the command**
(`Sources/TBDShared/TBDSkillContent.swift`, in the passage on a
`No agent named 'X' is reachable.` refusal): it names `tbd peer list` as the way
to find a row by its terminal id and worktree — every peer TBD can see, with the
worktree, terminal or remote session behind it. That file's substrings are
pinned by `TBDSkillContentTests`.

## The per-repository switch

Peer messaging is switched on per repository, in the repository's committed
`tbd.toml`:

```toml
[remote_sessions]
peer_messaging = true
```

The value is `true` or `false`. An absent file, an absent `[remote_sessions]`
table and an absent key all mean off. There is no machine-wide switch and no
"use the machine's setting" value: the setting is committed to the repository,
so it means the same thing on every machine that checks the repository out, and
a machine-wide value would mean only "this laptop's TBD database", which says
nothing about what a project has agreed to share.

**Anything that is not a clear `true` is off, and says why.** A value that is not
a boolean (the string `"true"` included), a `remote_sessions` that is not a
table, a file that is not valid TOML and a file that cannot be read are each
reported as a problem naming the file, and the switch reads as off. Sharing
sessions across machines must never happen by accident, so a file TBD cannot
understand fails closed and visibly.

**The repository's registered main checkout is the one whose `tbd.toml`
counts** — the path on the repo row, never a linked worktree's copy. What is
read is whatever that checkout's working tree holds: if the main checkout is on
a feature branch or carries an uncommitted edit, that is the answer. The
guarantee is therefore not "only the default branch decides". It is that there
is one answer per repository, and that a branch checked out in a linked
worktree cannot change it — any worktree can carry an unmerged edit to the
file, and if its copy counted, one experimental branch could switch on
cross-machine messaging for every session in the project. The switch scopes
whole repositories, which is why it needs one answer rather than one per
worktree. And a remote lane has no local checkout of its own — its row carries
a synthetic `remote://` path — so the repository's own directory is the only
local `tbd.toml` there is.

The switch applies in both directions, per repository:

- **Inward.** A provider session gets a shadow peer only if the repository it
  resolves to has the switch on. A `peer` line for a session in a switched-off
  repository is held back rather than published, and is counted separately from
  the unmirrored handles: it sited fine, and the repository declined it.
- **Outward.** A local session is announced to a provider only for a repository
  that has the switch on and in which that provider runs a session. This narrows
  the repository-scope rule under Trust; it never widens it.

**TBD opens a provider's `messages` stream once at least one repository the
provider runs sessions in has the switch on.** A provider whose sessions sit
only in switched-off repositories gets no stream, even while another provider's
repository is on. The decision is made where a provider's streams are armed and
again after every poll while no stream is open, so a repository switched on
while the daemon runs — or a provider's first remote lane in a repository
already switched on — opens the stream within one poll interval, with no
restart.

**The switch is re-read on every check, never cached.** The bridge's scope tick
re-reads it for every repository in scope, so turning a repository off retires
its outward announcements (`peer-gone` for each, as any scope change does) and
withdraws its shadows on the next tick, and turning it back on announces the
roster afresh and publishes the held-back shadows. The stream itself stays open
once opened, with nothing announced on it, until the daemon next restarts. A
failed database read can keep a repository out but never keeps a switched-off
one in. The outward scope replays its last known good value narrowed by
re-reading each repository's `tbd.toml` from the checkout that read recorded,
so a repository switched off while the database is failing still leaves the
scope. Inward, a shadow is withdrawn whenever TBD cannot confirm its
repository's switch is on — the switch is off, or the repository row, its
checkout or the read itself is missing — and is republished once it can.

**`tbd peer list` reports each repository's state** — on or off, the `tbd.toml`
it was read from, and any problem with that file — along with any provider that
runs sessions in a switched-on repository and has no stream open yet.

The switch is off unless a repository opts in, which is what the rule for
behavior that acts without a user gesture asks for: the bridge writes into a
directory shared with every session on the machine. Opting in is the gesture,
made by whoever commits to the repository, so there is no shipped default to
flip later.

## Conformance

TBD can verify its own half. The far half is prose a third party implements, so
the contract states what it cannot check, and the stream makes what it can
observable.

A conforming provider **MUST**: close and unlink its listeners when the link
drops; unlink every shadow it published when the stream ends; persist no frames
across a link drop; put the announced session's own id on every `peer` line it
writes; namespace names by the declared origin; pass message content
byte-verbatim; and never deliver a frame addressed to a handle it was not given.

The session id is the one of those TBD can check cheaply and answer for itself,
and the answer is the unmirrored count: a provider that omits it publishes
nothing, visibly, rather than publishing something wrong.

**A name is claimed once, and the first claim holds.** Two peers under one name
is a misdelivery rather than a display glitch, so a provider asked to publish a
name it already publishes leaves the incumbent as it is, does not publish the
second, and omits the refused handle from `peer-inventory`. The incumbent wins
because it may already be carrying traffic: a name that changes which session it
resolves to breaks a path that was working, where a refused newcomer is merely
unreachable and says so in the inventory diff. That omission is the whole
report, because nothing on this stream is acknowledged and a refusal has no
other channel.

The window that makes this more than a formality is a reconnect. TBD kills a
stalled link at the silence limit and dials again within a second, while the far
side runs its own timer from its own last activity — losing the transport and
noticing it are different events, so the previous connection's remote half can
still be publishing when the next one opens. Both connections carry names TBD
composed from the same origin, which does not change across a reconnect, so what
they publish collides exactly. Nothing in the protocol coordinates them: there
is no takeover frame and no generation number. The exclusion therefore has to
hold at the host rather than inside one process, and a per-process duplicate
check is the natural implementation and the one that fails here — the process
that would refuse the duplicate is not the process that published the
original.

TBD cannot detect a provider that buffers frames and replays them, or that
leaves stale shadows on a host TBD cannot sweep. The `peer-inventory` line is the
mitigation: TBD diffs the provider's claimed inventory against what it asked
for, logs the difference, and shows it in `tbd peer list`. A provider that
declares `messages` and leaks is visible as a divergence rather than a mystery.

**That inventory is emitted at least every 30 seconds** — the stream's own
silence limit, so a divergence is never more than one silence window old and any
connection that lives long enough for a leak to matter carries at least one. It
is a SHOULD where the keepalive is a MUST because the two absences cost
different things: silence past the limit means the link may be lying about
reachability and kills the connection, while a late inventory delays the
detection of a leak by exactly how late it is. TBD reads only the inventories
that arrive. A missing one is not a claim that the provider publishes nothing,
and never terminates the stream.

**A stale shim is silent, and that silence is answered rather than accepted.** An
old shim never declares `messages`, so TBD never invokes it — the safety half is
free from capability gating. But the result is a feature that simply does
nothing, which is the failure this contract's users have been bitten by before.
When a repository has peer messaging switched on and a provider does not
declare the capability, TBD says so in `tbd peer list` and in the provider's
diagnostics rather than showing nothing.

## Testing

- **The switch, both branches.** No switched-on repository: no helper spawns,
  no record is published, no stream is opened. One switched-on repository: the
  full path, including a stream that opens at the next poll after the switch
  turns on. The parser: `true`, `false`, an absent file, table and key, a value
  that is not a boolean, a `remote_sessions` that is not a table, and a syntax
  error. The stream decision: no repositories, all off, one on, and a provider
  whose sessions sit only in switched-off repositories while another provider's
  repository is on. And the filter in both directions: the outward scope leaves
  a switched-off repository out and follows the switch on the next read, and a
  shadow is held back, withdrawn and republished as its repository's switch
  moves.
- **The sweep, mutation-checked.** Plant a ghost record, a ghost socket, and an
  orphaned helper; assert all three are reclaimed. Then assert a *live* shadow's
  three artifacts survive the same pass — a reaper that eats live state is worse
  than one that leaks.
- **The Claude Code shape, pinned.** A test asserting a record with an unknown
  key is not listed, and one with the defined fields is. It fails when Claude
  Code's loader changes, which is the signal we want rather than shadows quietly
  vanishing.
- **Frames.** Oversized frames dropped and counted; a `message` naming an
  unannounced handle dropped; a `hello` and a `peer` line whose `protocol`
  differs from the one this build speaks dropped; attribution rewritten on every
  inbound frame; a handle outside the table resolving to nothing.
- **Scoping.** A local session in another repo is not mirrored; a non-TBD
  session is never mirrored.
- **Siting.** The join is asserted on the key, not on the outcome: a `peer` line
  announcing a handle and a name that are both wrong still sites, because the
  session id is right. A line whose session id names no adopted row, and a line
  carrying none at all, both go unmirrored and both are listed — and the second
  never reaches the resolver, which is what tells a recognised absence apart
  from an empty key handed downstream.
- **Link loss** closes and unlinks listeners on both halves.

## Rejected alternatives

- **A one-shot send verb plus a polled inbox.** Easier for a shell-shaped
  provider, but it needs a mailbox on the far side — a durable queue with its own
  reclaimer and eviction policy — and that invents store-and-forward semantics
  the local channel does not have. It also degrades link liveness to a staleness
  heuristic, when liveness is the property this design is built around.
- **The provider owning both halves.** Keeps transport knowledge in one place and
  leaves TBD depending on no Claude Code internals, but every provider then
  re-implements the fragile part, and being subtly wrong there is invisible — a
  relay that keeps answering after its tunnel drops looks healthy and eats every
  message. TBD would also have no way to clean up after a provider that crashed
  in a directory TBD manages.
- **TBD shipping both halves as a remote binary.** The best answer to fragility,
  and the door stays open: the remote half's contract is the same either way, so
  a shipped helper could later become its reference implementation. Rejected for
  v1 because TBD would take on building, versioning, and distributing a
  Linux-side artifact, which nothing in the repo does today.
- **A foreign `pidDomain` so Claude Code never reaps our records.** The
  investigation's original proposal. It survives the tunnel's life by opting out
  of the only collector that exists, and leaves permanent ghosts after a reboot
  or an uninstall — the cases where TBD is not running to collect.
- **Letting the newest publisher take a colliding name.** Reads as
  self-healing — the freshest announcement is the most current statement — and
  is wrong in the case that actually produces the collision. The two publishers
  are usually the same provider's remote half either side of a reconnect, so
  displacing the incumbent hands the name to a half whose link may itself be
  about to be killed, and does it by silently repointing a name that other
  sessions are already addressing. A misdelivery is the failure this rule
  exists to prevent, and it is worth an unreachable session to avoid.
- **A marker field inside the record.** Measured to make the record invisible.
- **A bounded in-memory buffer across reconnects.** Would ride out a wifi blip,
  but it is store-and-forward with a smaller number on it, and the number gets
  argued upward.
- **A machine-wide switch, alone or as a fallback for repositories that say
  nothing.** It would answer "has this laptop opted in", which is not the
  question: what may be shared is a property of a project, decided by the people
  who commit to it, and a machine-wide value would mean different things on
  different machines checking out the same repository. A fallback value would
  also make an absent key mean "whatever this machine says" instead of off.
- **A per-worktree switch, or reading the worktree's own `tbd.toml`.** It would
  let a branch in a linked worktree widen sharing for a whole repository, and
  give one repository several answers at once. The main checkout's copy is the
  one answer.
- **Treating a value TBD cannot read as on, or a string `"true"` as true.** The
  lenient reading is the one that shares sessions nobody agreed to share.
- **A wake handler in the daemon.** Unnecessary — the wall-clock watchdog already
  covers wake — and unavailable, since the daemon has no AppKit run loop.
