# Focus audio

## 1. Scope and ownership

The app delegate owns one timer and one audio controller. The Home button
controls the timer. Neither closing the popover nor closing Settings ends
an active session. The controller owns each change of source and the short
completion cue. Only the playback worker touches engine and file-reader state.

## 2. Interfaces

- `FocusAudioController(config:live:)` receives `setRunning(_:)`, `completed()`,
  `sleep()`, `wake()` and `shutdown()`. Import, restore, preview and stop-preview
  are explicit user actions.
- `FocusLoopPlaying.play(url:seamless:volume:onFailure:)` receives a local file,
  an indicator for a pre-edited loop and a linear gain in 0...1. Volume changes
  use `setVolume(_:)`. Shutdown uses `stop(immediate: true)`.
- `FocusAudioStore` manages a directory and an optional selection. The live
  root is `~/Library/Application Support/Pulse/FocusAudio/`.

## 3. Contracts

- Only the timer's completion closure may request an automatic cue. Its
  running-state publisher also emits false after cancellation. Reconcile
  the deadline before resuming audio on wake. Keep the timer independent
  of device availability, silence and file operations.
- AppConfig persists `focusVolumePercent` as an integer 0...100, default 35.
  Explicit zero suppresses the background only. `focusChime` is a stable
  system name, with Glass as the default. Preview cannot stack with itself
  or displace a completion cue.
- An optional locally provisioned `rain.wav` is already cut for continuous
  playback. The installer and the public repository never include personal
  audio. A clean installation can use the timer and cue without a background.
- A user import creates a uniquely named copy under the app root. Validate
  every channel through the end of the file before atomically switching
  `current.json` (selection UUID and display name). A successful decode can
  still contain NaN or infinity in floating-point PCM. Reject these samples.
  Resolve paths from managed IDs only. Do not delete original media.
  Keep retired copies available to any outstanding playback request until
  its fade has ended. Restore verifies the local default first.
- Bound decode buffers independently of file length. Prequeue the next
  buffer and smooth custom boundaries once. System audio callbacks enqueue
  work and return. They never synchronously tear down the engine. Never open
  an input, change the system volume or alter the screen recording filter.
- Treat pending writes as an exit barrier. The bounded automatic-install
  hold includes fades and completion playback. Test hosts with
  `PULSE_DISABLE_LIVE_USAGE=1` must never read the personal directory,
  open an output device or play a real cue through the live controller.

## 4. Validation and errors

| Event | Expected result |
| --- | --- |
| Import cancelled or invalid, unavailable default | Keep the last selection. Release the pending-write hold. Explain failures in Settings. |
| Output unavailable | Retry transient device errors within a bound. Allow the timer and separate reminder to work. |
| Fast cancel and restart | Invalidate delayed starts and stale callbacks before the next session. |
| Cue unavailable | Try Glass if different, then the system beep. Stop after one successful request. |
| Timer expires asleep | On wake, request one cue and leave the loop stopped. |

## 5. Examples

- Good. A local loop continues under the closed popover. Moving the source
  file after import leaves the managed copy playable.
- Base. With no background, starting and cancelling are silent.
- Bad. An invalid replacement overwrites the selected file before decoding.

## 6. Tests

Use temporary files, isolated defaults, an injected player and cue recorder.
Test successful and rejected changes, cancellation, restart, mute, footer
errors, file leases, volume persistence, overdue wake and playback counts.
Verify frame order across non-aligned wraps using offline rendering. Check
both languages in General and inspect the release bundle for private data.

## 7. Wrong vs correct

Wrong. Restart the player from a UI timer after a file finishes or play a
cue whenever the running flag becomes false. Correct. Keep a continuous
sample timeline on the worker and let the deadline owner decide completion.
