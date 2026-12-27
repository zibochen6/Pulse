# Local screen recording

## 1. Scope and trigger

Applies to Home recording, ScreenCaptureKit selection and streams, MP4 output,
quit and update safety, usage strings and recording tests. The minimum OS is
macOS 13. Keep live capture outside preview, demo and test hosts.

## 2. Signatures

- `RecordingPicking.pick(_ mode: RecordingMode) async throws -> RecordingSource?`
  returns the exact authorized filter, source geometry and a validity check.
  A nil selection means cancellation. An old request cannot satisfy a new one.
- `RecordingEngine.start(source:output:audioEnabled:onInterruption:)` returns
  after the first video append. `setAudioEnabled(_:)` gates system audio.
  `stop() async throws` closes and verifies one movie.
- `RecordingDestination.prepare(date:)` creates a private staging directory.
  `RecordingOutput.publish()` returns the exclusive final URL.
  `recoverAfterFailure()` returns a nonempty recovery URL when available.

## 3. Contracts

- Choose a single display, desktop-independent window or single-display region.
  On macOS 14+, keep the system picker's single-source authorization alive for
  the session. On 15.2+, verify the ID, plus owner PID for windows. Older
  opaque picker filters rely on the stream for window termination. On macOS
  13 and for regions, request shareable content only on explicit selection.
- Region coordinates are display-local logical points with a top-left origin.
  Round edges inward to backing pixels. Keep encoder dimensions separate from
  the crop. Never replace a missing source or invalid crop with an entire screen.
- Only register `.screen` and `.audio`. Never register a microphone, request
  its permission, open an input device or alter system routing. Disable
  `captureMicrophone` on macOS 15+. Verify the built Info.plist contains the
  localized screen and audio capture purposes and no microphone purpose.
- Use one serial sample queue, a three-frame capture queue, SDR BT.709 NV12,
  hardware-required H.264 and stereo 48 kHz AAC. Output stays within a 4K
  landscape or portrait frame at up to 30 fps. Preserve timestamps across
  video drops. Gate samples on the stream clock, including packets spanning
  a mute edge. Silence is written before encoding, without changing playback.
- Store only the custom directory URL under `screenRecordingDirectory`.
  Create the default Movies/Pulse directory on demand. Save within a unique
  private directory on the destination volume until verified. Never replace
  existing files. Log timings and counts only.

## 4. Validation and errors

| Event | Required outcome |
| --- | --- |
| Cancel, mismatch, stale callback, denied permission | No new capture. Release that request and allow a new choice. |
| Unavailable custom directory | Keep the selected source and offer another folder. Never recreate a missing volume. |
| No first frame in 8 seconds | Stop the stream and discard the failed writer. Do not show a running clock. |
| Sustained writer saturation or unsafe sound clock | Interrupt visibly. Leave already written data recoverable where possible. |
| Target disappears, lock or sleep | Stop once and attempt finalization. A minimized or static window alone is insufficient evidence of closure. |
| Finalization failure | Preserve nonempty temporary data. Never report a failed verification as success. |
| Quit or restart during recording | Finish once after confirmation. Cancel exit on failure or timeout. Keep existing draft guards. |

## 5. Good, base and bad cases

- Good. Toggle sound twice within one delayed audio packet and keep one file
  with silence exactly between the edges.
- Base. A static screen supplies a single frame. Its video track covers the
  recording through the last 100 ms, including when no sound arrives.
- Bad. A retry re-enables sound after a muted recording failed. Preserve the
  choice on retry and reset to sound on only for a fresh recording.

## 6. Required tests

Run `ScreenRecordingTests`, `RecordingPickerTests`, `RecordingPanelTests`
and `RecordingEngineTests` with live services disabled, in both languages.
Use generated samples to verify durations, end-frame decode, mute boundaries
and synchronization. `TEST_RUNNER_PULSE_RECORDING_STRESS=1` selects a 30-minute
synthetic timeline. It does not measure 30 minutes of wall-clock recording.
For device checks use only approved test content and isolated destinations.
Record output channels and sample rate through start, mute, resume and stop.

## 7. Common failure and correction

A duration marker alone can leave a single encoded frame only a few
milliseconds long. Keep one last frame, submit a retimed copy when needed
and only when the video input is ready, then end the session at the stream
clock. Bound the drain. Appending to a saturated input can raise an Objective-C
exception. Check the writer result, playable video track and a decoded frame
before publishing. A nonempty file alone cannot establish success.
