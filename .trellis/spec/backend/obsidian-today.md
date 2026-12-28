# Obsidian Today Tasks sync

## Scope and ownership

The desktop Personal Dashboard plugin owns the Today Tasks projection and its
writeback to Markdown. After pairing, Today Tasks occupies the pinned first tab
of Pulse's shared task tag bar alongside the user's independent local tag lists
(such as Work or Notes), including while Obsidian is unavailable. Each app's
storage remains separate. Disconnecting the vault restores the default local
Todo tab. Day boundaries follow the Mac's local calendar date. Pending adds take
the day of their first writeback. Targeted changes require the task to still be
in that day's plan.

## Local protocol

The channel is `Application Support/Pulse/ObsidianToday/v1/<vaultID>` under the
current user's Library. The vault ID is the lowercase SHA-256 of the
NFC-normalized POSIX real path, encoded in UTF-8. Use private directories and
reject symbolic links in the channel. Never put live vault paths or task
content in logs, repository fixtures or release assets.

Pulse alone atomically replaces `client.json`. It contains `version: 1`,
`vaultID`, `enabled`, and `operations`. `cache` and `failures` are optional
Pulse-local state. Each operation has a lowercase UUID `id` and one of:

| Kind | Operation fields |
| --- | --- |
| `add` | `title` |
| `complete` | `taskID`, `day`, `expectedTitle`, `expectedCompleted`, `completed` |
| `delete` | `taskID`, `day`, `expectedTitle`, `expectedCompleted` |

The plugin alone atomically replaces `board.json`. It contains `version: 1`,
`vaultID`, `heartbeat` in epoch milliseconds, and `receipts` with `id` and
`code`. When the plugin has a usable snapshot it also includes both `day`
(Gregorian YYYY-MM-DD) and `tasks`. Tasks carry an opaque SHA-256 `id`
derived from the dashboard task key, `title`, `completed`, and `source`
(`quick`, `project`, or `habit`). Habit rows are scheduled from
`看板/习惯/设置.md`, support bidirectional `complete` check-ins (written to
`看板/习惯/记录/YYYY-MM.md`), and reject `delete` with `unsafeDelete`. The plugin
loads today's habit settings and current month's check-in record directly via
`HabitStore.loadDay` so it does not depend on `vault.getMarkdownFiles()` startup
indexing, and surfaces `sourceUnavailable` if the current month record is
corrupt. Allowed issue codes are `sourceUnavailable`,
`protocolMismatch` and `storageUnavailable`. Receipts use `applied`,
`conflict`, `expired`, `unsafeDelete` or `invalid`.

## Change notifications

Watch the validated channel directory for atomic replacements, coalesce bursts
and rebind after directory replacement. Release the watch on disconnect or vault
change. Schedule expiry from the 12-second heartbeat and refresh on wake, day
change and a low-frequency fallback. Check file ownership and bytes even when
reusing a decoded client document.

Publish `TodayTaskBridge.currentDay` independently of row equality after
the generation and observation-order checks. Reset it on vault replacement.
Keep the bridge's unfinished-first projection and source order within each
group. The [view's visit order](../frontend/state-management.md#built-in-tasks)
is transient. Never persist it to a board, queue, cache or completion log.

## Consistency checks

- Revalidate task identity, date, title and completion against the current
  dashboard transaction. Delete only a safe standalone quick-capture row.
  Removing a project task from Today updates its plan instead of its note.
- Keep queued edits until an acknowledgment. Hold an applied overlay while
  a fresh snapshot is unavailable. Preserve failed actions with a separate
  explanation. An explicit conflict retry uses a new operation ID and a
  recently read row that still matches the original identity and title.
- Do not collapse same-title tasks. Durable operation IDs allow replay after
  interruption and distinguish identical captures. Offline queues are scoped
  to one vault and can resume on reconnect.
- Reject adding a quick task whose trimmed title matches an active
  today-scheduled `.habit` row in both Pulse (`TodayBridgeError.duplicateHabit`)
  and Personal Dashboard (`dailyBoard` inline capture). If an offline-queued
  `add` collides with a scheduled habit when replayed by the bridge, record its
  receipt as `applied` without appending a duplicate line to `看板/随手待办.md`.
- Validate malformed or incompatible files without replacing their bytes.
  Preserve the last readable current-day snapshot when connection or source
  reading fails. Expire the presence indicator after the heartbeat becomes
  stale. A previous-day snapshot must not masquerade as today's list.
- Keep all I/O out of SwiftUI. `TodayBridgeStorage` owns the sequential file
  operations. The app delegate owns the shared bridge and retains per-vault
  drafts across Home, Settings and dismissal. Unsaved drafts and short local
  writes participate in the app's exit/update policy. Durable queued writes
  don't prevent relaunch.

## Monthly completion review log (replaced by Daily Note Completion Sync in 0.1.52)

Starting in 0.1.52, `TaskDiaryLogController` and the serial `TaskDiaryLogStore`
actor replace the standalone monthly review log (`看板/待办复盘/YYYY-MM.md`) as
the single completion destination. Completed tasks from all sources (local lists,
daily repeating tasks, and paired Today Tasks including habits) are written
directly into the completion day's Obsidian daily note using a configurable
relative path template (default `Daily/{YYYY}/{YYYY-MM}.md`, supporting `{YYYY}`,
`{MM}`, `{DD}`, `{YYYY-MM}`, `{YYYY-MM-DD}`).

- Entries are written directly under `## YYYY-MM-DD` (matching `## YYYY-MM-DD` or
  `## YYYY-MM-DD <suffix>`) with no tag/group heading:
  `- ✅ ~~<title>~~ \`HH:mm\` <!-- pulse-diary:<key> -->`.
- Missing date headings are inserted in ascending chronological order (appended
  at the end when newer than existing dates). Frontmatter, prose, CRLF/LF line
  endings, and blank lines outside Pulse-managed lines are preserved losslessly.
- Unchecking removes the matching line (across day/month boundaries via
  `Application Support/Pulse/daily-diary-log-index.json`) and prunes a date
  heading only if it has zero remaining non-blank lines.
- Deleting a completed task, deleting a tag list, archiving, removing a Today
  task in Obsidian, or daily repeat reset on the next day **preserves** the
  diary entry.
- Both `TaskCompletionLogStore` and `TaskDiaryLogStore` reuse
  `TaskMarkdownFileIO` (`lstat` regular/directory/intermediate-parent checks
  rejecting symlinks, atomic writes, and exact byte read-back verification).
  `diaryLog.hasPendingWrite` participates in `PulseExitPolicy.hasPendingWrites`.

## Verification

Use a temporary vault and a separate channel for tests. Exercise both
directions with Swift and Obsidian, rollback and replay scenarios, identical
titles, unrelated note-byte preservation, missing sources, stale checkbox
changes, and project plan removal. Keep the actual vault for read-only
post-install verification.
