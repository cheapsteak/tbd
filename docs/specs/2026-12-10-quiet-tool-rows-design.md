# Quiet tool rows

## 1. Summary

The transcript pane folds each run of tool work into one group with a title. Quiet tool rows make
that group and the rows inside it smaller and calmer, modeled on Claude Desktop: the title is one
gray line with its disclosure arrow right after the words, the title counts only tool calls, a
failed step leaves the group closed, and the rows inside an open group lose their box, their time
and their tool-name prefix.

One app setting, **Quieter tool rows**, controls the whole look. It is on by default. Turning it
off gives the transcript exactly as it was before this change.

## 2. Problem

One real turn shows the cost. Claude ran six shell commands; a guard hook added the same
131-character note to three of them; one command failed because the hook refused it. The pane drew:

- a boxed title, "Including 3 context injections, running 6 shell commands…", with a red "1 failed"
  pill;
- the group already open, because a failure opens a group by default;
- nine boxed rows under it, each about 26 pt tall with the intercell gap: six "Bash <description>"
  rows and three identical "PreToolUse:Bash · 131 chars" rows with a "hook" pill;
- the same "12:07 PM" or "12:08 PM" on the right of every row.

That is ten rows, about 260 pt, for two sentences of work. The time repeats on every row, the word
"Bash" repeats the terminal icon, the hook notes are a third of the rows and of the title, and the
open group pushes the assistant's next sentence off the screen.

## 3. Reference: Claude Desktop

Claude Desktop shows a run of tool work as one line of gray text in the prose column, such as
"Searched the web", with a small arrow right after the words. The line has no box, icon, time or
pill. Its strings count commands as "Ran a command" and "Ran {count} commands", not "shell
commands". This design follows that look. It keeps TBD's own clause vocabulary for everything
else, which reads the same as Claude Code's terminal summary.

## 4. Design

### 4.1 The setting

- **Key** – an app-only `UserDefaults` key, `quietToolRows`, read through
  `AppState.quietToolRowsKey` and `AppState.quietToolRowsDefault` like `enableTranscript`. No
  daemon column: the setting changes only how the app draws rows it already has.
- **Default** – on (`quietToolRowsDefault = true`). An unset key follows the default; an explicit
  choice survives any later change to it.
- **Toggle** – "Quieter tool rows" in Settings, beside "Live transcript pane", with help text that
  says what it changes.
- **One switch** – the setting turns on every part of §4.2–§4.6 together. There is no separate
  switch for a part.
- **Scope** – all three panes that use `TableTranscriptView`: the live transcript, the history
  pane and the remote-session transcript.

Changing the setting rebuilds the presentation and reloads the open tables, so every row is
measured again at its new height.

### 4.2 Group title

The title is plain secondary text with the disclosure chevron right after it, not at the far
right of the row. It has no background box.

The title counts tool calls only. The `context` bucket (hook output, injected CLAUDE.md and
@-mentioned files, system reminders, background-task notifications) and the `skill` bucket (skill
bodies) leave the phrase. A group whose members are all injected text keeps today's phrase, such
as "Included 3 context injections", because a title with no clause says nothing.

The `bash` clause says "command" and "commands" instead of "shell command" and "shell commands".

Injected rows stay members of the group. Opening the group shows them, and they still keep a run
of two or more grouped, so one command plus one hook note is a group titled "Ran 1 command".

### 4.3 Failures

A failed step no longer opens its group. The title ends with "· 1 failed" ("· 3 failed") in the
system red, as text, with no pill. The accessibility label still reports the count.

A group that needs a response (an `AskUserQuestion` call) still opens by default, as today: the
user must act on it, and a failure needs no action from them.

A user's own open or close of a group still wins over either default, as today.

### 4.4 Rows inside an open group

- **No box** – the row has no background fill and keeps the hover highlight, so the user can still
  see what a click will open.
- **Shorter** – top and bottom insets drop from 4 pt to 2 pt. The intercell gap stays 4 pt,
  because it also spaces the prose bubbles.
- **Indent** – a row that sits under an open group's title is indented so its icon lines up past
  the start of the title. The projection marks these rows; a row outside a group has no indent.
- **No time** – the row shows no timestamp. The detail overlay that a click opens still shows it.
- **No tool-name prefix where Claude wrote the text** – a Bash row shows its description alone,
  and an Agent row shows its description alone; the icon names the tool. Rows whose leading word
  says what happened keep it: Read, Edit, Write, Grep, Glob, WebFetch, WebSearch, and MCP or other
  tool names.
- **Failures as text** – a failed row ends with "failed" (or "error") in red text, with no pill.
- **No kind pill on injected rows** – a hook row shows its source and size, such as
  "PreToolUse:Bash · 131 chars", without the "hook" pill; the info icon marks it as injected text.
  Neutral detail pills, such as "all" on an Edit that replaces every match, become tertiary text.

### 4.5 Single rows

A run of one tool call is not grouped, as today. It gets the same plain look as a row inside a
group, without the indent. So does every other row drawn with the activity box today: a thinking
row, a compaction marker, a skill body, a background-task notification. One look for every
activity row keeps one row height, so the table's height estimate stays exact for all of them.
Subagent summaries keep their own plain style.

### 4.6 Space around Claude's messages

Claude's messages draw no bubble, yet each keeps the padding a bubble needs: 8 pt inside and 8 pt
outside, above and below. With the 4 pt gap between table rows, a tool line between two messages
had 22 pt of empty space on each side, and two messages in a row had 36 pt between them.

With the setting on, Claude's messages drop the 8 pt inside padding and keep the 8 pt outside. A
tool line then has 14 pt on each side, and two messages in a row have 20 pt between them. The
user's own messages and peer messages draw a bubble, so they keep both paddings.

The repository owner chose this from a mock of three options. The rejected one cut the outside
padding to 4 pt as well: 10 pt around a tool line and 12 pt between messages, close to the
spacing between paragraphs inside one message, so separate messages would no longer read as
separate.

### 4.7 Where the code changes

- **`TranscriptPresentation`** – takes the setting as an input to `build`, and so to the memo key.
  With it on, `activityPhrase` skips the `context` and `skill` buckets unless they are the only
  ones, the `bash` noun drops "shell", a failure no longer sets the default disclosure, and each
  node emitted under an open group carries a group-member mark.
- **`ActivityRowFormatter`** – with the setting on, drops the timestamp, the Bash and Agent
  prefix, the kind pill, and turns error and neutral pills into text badges: plain colored text
  with no capsule. They stay badges, not title text, because the title truncates and a badge does
  not, so a long description cannot push "failed" off the row.
- **`ActivityRowCellView`** – a quiet chrome style: no fill, smaller insets, an inline chevron for
  a group title, and a leading indent for a group member.
- **`TranscriptBubbleGeometry`** – the inside padding depends on the role and the setting: zero for
  an assistant message with the setting on. Measuring and drawing read the same value, so a
  message's measured height still equals its drawn height. A flip of the setting recomputes the
  exact height of an assistant message from its cached block heights, so a message far above the
  viewport keeps an exact height.
- **`TableTranscriptView`** – the activity row height follows the style, so the table's exact
  heights stay exact; a change of the setting reloads the table.

The SwiftUI activity cards are not in scope. The table renders every activity row through the
native cell; the SwiftUI rows remain only for hosted cards such as `AskUserQuestion`.

## 5. Rollout

The setting ships **on**. The repository's rule is that a change which hides, folds or regroups
rows users rely on ships off first and soaks. This change departs from it at the repository
owner's request, for three reasons:

- it destroys nothing: every row is still in the transcript, one click away, and each detail
  overlay is unchanged;
- it acts on no session: it changes drawing only, and sends no input and kills no process;
- the off switch is in Settings from the first release, and turning it off restores the
  transcript exactly.

The setting stays as the off switch while the look settles. Removing it later needs no
migration, since an app-only key needs no cleanup.

## 6. Rejected alternatives

- **Hide hook notes entirely** – the rows would vanish from the transcript, and a user debugging a
  hook would have no place to see what it added. Keeping them inside the group costs nothing while
  the group is closed.
- **Keep counting injected text in the title** – the title would still lead with notes the user did
  not ask for, which is the noise this change removes.
- **Keep failures opening the group** – a refused or failed command is common in agent work and
  rarely needs the user's action; the red count in the title says enough until they open it.
- **One switch for each part** – five switches would let the parts drift into combinations nobody
  tests. One setting turns the whole look on or off.

## 7. Testing

Each test runs with the setting on and with it off, and checks that the off branch matches
today's output.

- **Presentation** – titles with and without injected members, a group of injected text only,
  the "command" noun, the default disclosure of a failed group and of a group that needs a
  response, the group-member mark, and a memo that does not serve a result built under the other
  setting.
- **Formatter** – Bash and Agent rows without a prefix, Read and Edit rows with their verb, no
  timestamp, error text instead of an error pill, a hook row without its kind pill.
- **Table harness** – row heights under both styles match the measured cells, and changing the
  setting re-measures rows that are already on screen.
- **Message spacing** – an assistant message's measured height equals its drawn height under both
  settings; with the setting on it is 16 pt shorter than with it off, and a user or peer message is
  the same height under both.
- **Settings** – the toggle reads and writes `quietToolRows`, and an unset key reads as the
  default.
