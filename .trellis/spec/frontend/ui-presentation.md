# UI presentation, windows and lifecycle safety

## 1. Scope / Trigger
Use for shared visual controls, independent Settings, provider connection status,
session drafts, native menu/drag holds, localization and restart/quit routing.

## 2. Signatures
`SettingsWindowController` owns one 720 × 560 native window. `SettingsPresentation`
owns category, expanded providers and in-memory credential drafts. `ProviderID`
is codex/vip/deepSeek/antigravity. `ProviderConnectionState.resolve(hasCredential:configurationError:state:)`
maps the existing refresh result. `PulseExitPolicy` computes automatic-install,
pending-write and discard-confirmation decisions. `PopoverInteractionHolds`
aggregates editor/menu/drag sources and issues identity-checked leases.

## 3. Contracts
- AppDelegate owns one instance of each existing controller and the task
  presentation; do not create second stores/refresh loops for Settings.
- Settings ordinary reopen preserves category. Explicit provider/category links
  navigate there. Mark the settings window open before closing the popover to
  prevent an automatic-install idle gap. Closing the window retains session
  inputs, releases active focus and never quits the app.
- Credential text lives only in memory until an explicit Keychain save. It
  survives category changes; success/cancel clears its matching draft. No
  credential text in logs, preferences, snapshots or promotion fixtures.
- The opt-in Gemini card uses the Antigravity controller. Its percentage is
  the 5-hour bucket by ID. Its detail page keeps the shared Gemini weekly and
  Gemini 4 Argon weekly allowances visibly distinct.
- Stored key alone means configured, not connected. No key -> Not connected;
  loading with key -> Verifying; successful data -> Connected; failed/partial
  data -> Needs attention. Reuse existing credentialsDidChange generation
  handling, request timeout and refresh cadence.
- `hasUnsavedEdits` includes hidden/folded task and Settings inputs. It is not
  equivalent to current focus/hover suspension. `hasPendingWrites` also blocks
  restart. Auto-install requires both surfaces closed and neither condition.
- Every UI explicit restart/quit performs preflight before installer invocation.
  Continue editing cancels; explicit discard clears session inputs and proceeds
  once writes finish. Ordinary window close does not discard or prompt.
- The Home focus control observes an app-owned 30-minute session. It continues
  across popover closes and counts sleep toward its continuous-clock deadline.
  Completion plays one chime, cancellation is silent, and the status item
  continues to show the selected menu bar subscription (`menuBarProvider`,
  default Codex, switchable to Antigravity with matching template icon). Explicit quit/restart ends the in-memory
  session. A staged automatic update waits for the session to finish or cancel.
- General → Focus sounds shares the app-owned `FocusAudioController` and
  `AppConfig`. The picker and volume slider follow the saved choice. Changing
  volume affects the background only. Offer restore only for a custom choice
  with a local default. Closing Settings ends a preview and leaves the timer
  alone. Preserve file names verbatim and localize labels and errors. See
  [Focus Audio](../backend/focus-audio.md) for playback and import boundaries.
- Preserve native text responder-chain Undo/Redo, Cut/Copy/Paste/Select All.
  App commands add Settings, Close and Quit without hijacking text Undo.
- A pointer-opened popover starts with no focused action highlight. Custom
  buttons use a single inset indication during keyboard navigation on macOS
  14+. Apply focusEffectDisabled only to those buttons; use native focus on
  macOS 13 and keep native text-field focus in both cases.
- Holds are source-scoped. An old lease cannot end a later session after reset.
  NSMenu tracking brackets menu holds; native NSDraggingSource end handles drop,
  outside release and Escape. `dropExited` must not terminate a drag hold.
- Shared adaptive tokens own color, spacing and motion. Press and keyboard
  focus update immediately. Scope release and hover animation to the fill.
  Route changes replace the toolbar title directly. Only the new live body
  fades in over 140 ms. Avoid overlapping different titles or task counts.
  Fade in the composer options alone over 120 ms. Keep native field geometry,
  first focus and option removal immediate. The 160 ms tag reorder starts
  only on a new non-nil `pendingTagOrder`. Acknowledgments, creation and
  deletion cannot start it.
- For local and Today rows use `TaskCheckboxGlyph(completed:)` with
  `TaskCompletionTitle(text:completed:)`. After a verified save or durable
  enqueue, fill, check stroke and text strike start together (60/85/115 ms).
  Reverse from the current progress in 85 ms. Use the native text layout
  for each line. Restrict the masked strike overlay to intermediate frames,
  exclude it from hit testing and accessibility, and keep the text readable.
  Pending controls remain disabled with undimmed glyphs. Preserve each row's
  bounds, identity and other actions. Reduce Motion displays the final state.
- Share the 150 ms busy glyph for ongoing activity. Reserve the slot and update
  the true state and action availability immediately. An operation ending
  before the threshold keeps its previous glyph. Unmounting cancels pending
  feedback. Reduce Motion makes custom transitions immediate and displays
  static busy feedback.
- Tag dragging uses NSDraggingSession. Drive edge scrolling with the view's
  display link on macOS 14 and elapsed-time stepping on macOS 13. Store the
  current geometry for input. Publish only changed visual drop targets.
  Release the scroll driver and drag state at session end.
- The dashboard uses one adaptive paper layer over the native AppKit backdrop per
  window. Settings General and the menu bar panel share a 0–50 percent preference
  in 5-point steps, default 25. Zero, Reduce Transparency and detached render
  fixtures use opaque paper. The system override never updates the saved value.
  The window tint and paper cards share the transmission so their opacity does
  not compound into an effectively solid panel. Apply it to card fills while
  keeping labels, borders and controls legible. Render tests must sample inside
  visible cards as well as the window margins at low and high settings.
- The dashboard palette uses ink, pastel paper for provider
  cards, green selection, and separate semantic and keyboard focus colors.
  Apply the common paper perimeter through `pulsePaper`. Task cards share the
  neutral `taskCardSurface` fill, 14-point rounded perimeter, `TaskCardHeader`
  status/progress hairline bar, refined 4.5-point-radius completion glyph, and
  full-width ghost Add task trigger. Paired Today and custom tag lists share
  identical card outer padding and compact popover height accounting across the
  tag bar, inline `LocalTagEntry`, card header, rows, dynamic composer/options,
  error banners, and `LocalDeletionUndoBar`. In `TaskTagBar`, custom tags keep
  rename, delete, and reorder in context menus and the tag manager without a
  trailing ellipsis button, so pill spacing stays even and selection never
  shifts sibling tabs.
- Preserve task list order and drafts. Keep the composer outside the scrolling
  rows. When paired with Obsidian, `HomeTaskLists` keeps the shared `TaskTagBar`
  pinned above Today Tasks (default tab labeled Today Tasks, custom tag tabs
  alongside it) and keeps `LocalDeletionUndoBar` visible across tabs. Today
  habit rows display a muted repeat badge and omit delete actions. The pending
  count uses the existing header and the clock uses the trailing action slot.
  Keep the offline explanation and actionable failure banners available.
  Give failures and tasks separate lazy stacks in the same scroll view.
  Mixing tall notices into the task estimate makes compact height oscillate.
  A single conflict should expand the card once and dismissal restore its size.
  Settings → Tasks always shows
  Obsidian pairing, the completion review log card, and custom tag management.
  Quick Copy rows show
  saved names and reserve the trailing confirmation slot so the copy label
  can change without shifting the row or its actions.
- English/zh-Hans resources follow system language. Localize computed strings
  as well as SwiftUI literal labels. Keep user data, provider IDs, currency codes,
  storage keys and accessibility identifiers invariant. Todo is a reserved name.
- Promotion renders real product components with isolated task/preferences and
  synthetic provider data. Label samples, disable live services/updates and
  never include real account data. Test renders are separate from runtime proof.
- `PulseRuntimeServices` must also isolate the app delegate's test host, not
  just individual test fixtures. With `PULSE_DISABLE_LIVE_USAGE=1`, credential,
  usage, login-item and updater dependencies are inert. Manual refresh, opening
  the popover or clicking a test-host control must not escape that boundary.
  Select dependencies before constructing live clients.
- Reorder completion must reconcile `pendingTagOrder` against stored tags in
  the operation completion path, independently of mounted views. Navigating
  away before success must not leave a permanent pending-write/quit blocker.

## 4. Validation & Error Matrix

| Condition | Required result |
| --- | --- |
| Settings opened repeatedly | Same window and shared controller identities |
| Invalid saved key | Needs attention, never Connected |
| Switch category/close with input | Preserve session draft |
| Hidden draft or pending write | Automatic installation remains blocked |
| Cancel explicit restart/quit | No installer or termination side effect |
| Menu ends during drag/editor | Other source still holds panel |
| Old end callback after reset | Does not release new lease |
| Reduce Motion press | No instantaneous scale change either |
| Quick model detection ends within 150 ms | The refresh icon stays put and status text updates immediately |
| GIF copy succeeds then fails | Clear prior success and its timer, keep Save As in place |
| Chinese dynamic message | Correct localized format with all arguments |

## 5. Good / Base / Bad Cases
Good: save and verify a service, see its true status, revisit Settings at the same
category. Base: unconfigured service offers Connect. Bad: invalid key looks
connected, a hidden draft is lost during auto-install, or cancelled drag locks
the popover open forever.

## 6. Tests Required
Connection-state matrix; singleton window/open-close and explicit destination;
cross-category drafts; automatic install surface/dirty/pending matrix; cancelled
restart before installer; overlapping/stale holds; 100-tag navigation and draft
delete guards; format/key localization tests; rendered real sizes in both themes
and languages. Record native mouse/keyboard/IME checks and inaccessible tools
honestly rather than inferring success from screenshots.

For native render tests, measure SwiftUI layout through passive anchor
preferences (as with provider-header bounds). XCTest hosting windows may omit
virtual SwiftUI accessibility nodes even when the visible app exposes them.
Do not treat an absent in-process AX node as proof a control was not rendered,
or assume a SwiftUI identifier is copied onto a bridged NSTextField. Keep
geometry assertions independent from native input/focus assertions.

The opt-in `UIDemoExportTests` export accepts
`TEST_RUNNER_PULSE_UI_DASHBOARD_STILLS_ONLY=1` to render Home, Settings, Quick
Copy, all provider details, tags and recording edits in both appearances without
recording motion frames. Pass `-testLanguage` and `-testRegion` alongside the
fixture language to localize system-formatted dates and static SwiftUI text.

## 7. Wrong vs Correct
```swift
// Wrong: a key exists, so the account must work.
let connected = configuration.hasAPIKey
// Correct: availability and the existing refresh result jointly determine UI.
let state = ProviderConnectionState.resolve(
  hasCredential: configuration.hasAPIKey, state: usage.state)
```

Never start an update installer and only then ask whether unsaved edits may be
discarded. The decision belongs before `restartToUpdate()`.

## Home network status

Keep the leading control on Home within 165 points. Preserve the positions of the
five action buttons (recording, focus, quick copy, toolbox, settings) and the
provider divider. The menu bar icon remains unchanged.
The app delegate owns one network controller. Checks run only on Home unless
the user enables background checks in General. Use a one-minute active interval,
five minutes while idle or in low power mode with Home closed, and pause on sleep.
Reuse recent matching local guard samples read-only. Show source and per-site times.
A missing address may be filled by a single trace while Home is visible. Force a
full in-process check on click. Do not spawn curl processes or poll for completion.
Tests and previews inject synthetic results under PULSE_DISABLE_LIVE_USAGE.
On route changes or wake, discard the exit and reject responses from the prior
generation. Do not log or persist addresses, or display the IP outside the tooltip.
Cloudflare reports the observed exit. Use at least three valid first-byte samples
for the median. Never fall back to direct requests when a configured proxy fails.

With no system proxy, accept the optional local TUN report only from private,
owner-only storage with a fresh timestamp, a live process, an active tunnel
interface and a running Clash Verge app. Treat a missing report as unknown.
In default read-only mode, use the existing measurement fallback and never read subscription configuration.

In the explicitly enabled integratedRouteMonitor mode, the same controller owns
the six-site probe and right-click actions. Keep route history anonymous and
notifications opt-in. Only touch the existing OVERSEAS_V2 selector while Clash
Verge owns a live rule-mode TUN with no system proxy. Recheck ownership before
writes. Never start a tunnel or drive a client through simulated UI input.
Longmao node changes remain manual. Sleep, pause and cancellation stop checks.

## Toolbox window and Video to GIF

`ToolboxWindowController` owns one singleton `720 × 520` native window styled
like Settings (adaptive paper opacity over a behind-window `NSVisualEffectView`
and shared `PulsePopoverFocus` monitoring). Both `SettingsWindowController` and
`ToolboxWindowController` use `.fullSizeContentView` with
`titlebarAppearsTransparent = true` and extend the single behind-window
`NSVisualEffectView` and adaptive paper tint through `.ignoresSafeArea()` /
`ignoresSafeAreaEdges: .all` so native titlebars remain frosted and legible
over any background. Views read `\.pulseHasWindowTitlebar` to draw a subtle
1-point horizontal separator beneath the titlebar without adding a second tint
layer. `ToolboxPresentation` owns the
selected `ToolboxTool` and the persisted pin-on-top toggle (`toolboxPinnedOnTop`,
default `true`, switching between `.floating` + `.moveToActiveSpace` and
`.normal`) so Finder does not obscure the drop zone while dragging files.
`PulseExitPolicy` blocks automatic updates whenever `toolboxOpen` or
`toolboxJobActive` is true.

The Video to GIF tool runs off the main actor through `VideoToGifConverter`,
using a two-pass FFmpeg palette pipeline (`palettegen=stats_mode=diff` +
Bayer `paletteuse=diff_mode=rectangle`) plus Gifsicle `-O3 --lossy` when
available, keeping the post-optimized output only when valid (`GIF8` header)
and strictly smaller. Pipe `stdout` (`-progress pipe:1`) is drained
continuously and `stderr` writes to a temp file to prevent deadlocks; task
cancellation terminates the active subprocess. If FFmpeg is unavailable, it
falls back to `AVAssetImageGenerator` + `ImageIO` GIF encoding. Completed GIFs
render in an `NSImageView` wrapper with `animates = !reduceMotion`, support
drag-out, Show in Finder, Save As, and pasteboard copy carrying both file URL
and raw `UTType.gif` bytes. Size `GifCopyButton` for both localized labels.
Switch text and icon immediately, animating only the confirmation tint. The
last successful copy owns two seconds of feedback. Failure clears it.
Switching presets re-converts the current source
reusing the generated output path.

## Resource Monitor

Home places one compact resource button inside the measured header below the
existing toolbar. Keep the status item intact. Both that shortcut and a
resource notification open the resource pane of the same toolbox. Switching
tools must preserve GIF conversion state, pinning, and update holds.

Keep the Home readout borderless and align its numbers independently of
changing digit counts. Leave space before the provider cards without increasing
the measured header height.

Update live readings independently of row order. Hold positions across the
whole table during hover and selection, including a target located from history.
Expand only the requested family. An exited or changed instance keeps an
unavailable slot without an action until sorting resumes. Cover swapped ranks,
PID reuse and parent/child duplicates in regression tests.

Share one app-owned controller. Collect outside the main actor and pause on
sleep. Retain only five minutes of in-memory samples using continuous time.
A gap or counter reset invalidates rates. Show unavailable values separately
from zero. Host CPU uses all cores as 100%, a process uses one. Show disk scope,
network scope, proxy limitations and partial totals. Revalidate helpers and
group by app instance, never by name.

For `ResourceRanking.items(in:retaining:held:)`, the current frame supplies
values. An unchanged ranking before its deadline or under a hold may use
unsorted input for slot lookup. Sort on a new ranking, an expired unlocked
order, or release of the hold. A historical frame always gets its own order.
Compare held values, identity, placeholders, and disclosure state with a
fully sorted reference, including the 4,999/5,000 ms boundary.

Keep the compact history lossless. `ResourceUsage` distinguishes each absent
reading from every Double value. `ResourceApp` owners are immutable and compare
by their fields across snapshots. `ResourceNative.sample(previous:)` may reuse
decoded labels only for the same pid, launch time, uid and current nonempty
path bytes. Unreadable paths must use the current kernel name. A changed path,
including canonically equivalent text with different UTF-8 bytes, must reset
the process delta baseline. Never skip a native identity or permission check.

Measure both closed-window CPU and time to layout the latest frame on reopen
before changing view subscriptions. A closed host can retain SwiftUI state.
Suppressing all updates can move a full list rebuild into the next click.

History is read-only. Locate may only reveal the same live instance. Hold the
target across reordering, check user, identity, path and protection again at
execution, and never fall back to killing by name or a bare PID. Confirm actual
exit. Offer force only after an unsuccessful normal request and require a
separate confirmation. Exercise termination only on disposable fixtures.

Resource alerts have their own opt-in preference. The simulation and test
hosts must not start live monitoring, request notification permission or modify
the user's actual preferences. Test both languages and appearances, history
and identity changes, denial and cooldown, and the installed helper lifecycle.

## Screen recording

Keep the Home recording button next to the scissors. Opening the toolbar
clears popover reopen intent. The application delegate owns one lazy
`ScreenRecordingSession` independent of Home and Settings. Only an explicit
Start on a current source may begin recording. A dismissed active toolbar
leaves the stream alive. Reopening during selection cancels the pending picker.
Keep the bottom actions stationary as hints and errors change height.

The usage status item stays independent. Create transient mute and stop
buttons only for recording, update elapsed time locally and remove the timer
during saving. Register Control–Option–Command–R only while recording and
retain a visible control if registration fails. Show the final path only
after publishing. A recovery file gets a failure message and Finder action.
See the [capture and output contract](../backend/screen-recording.md).
