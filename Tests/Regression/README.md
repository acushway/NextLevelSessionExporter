# Export regression tests

Run `bash Tests/Regression/run.sh` on macOS with Xcode installed. The tests
compile the library source directly and exercise the real AVFoundation reader,
custom compositor and H.264/AAC writer. No Photos library access is required.
macOS video encoding services must be accessible (a restrictive sandbox can
prevent fixture generation). Generated clips remain in the printed temporary
directory for inspection.

The suite checks frame counts, every source/export presentation timestamp,
compositor request times, export duration, and audio presence/duration. Cases
cover 24/25/30/50/60/120/240 fps, fractional rates, variable rates, a scaled
composition, MOV/MP4 output, and a 30 fps preview. It also verifies the default
writer precision remains zero and a caller that leaves it unset exports normally.

`videoMediaTimeScale` is opt-in. Set it before `export()` when higher timestamp
precision is required; `120000` represents common integer and NTSC rates exactly.
Use `videoComposition.sourceTrackIDForFrameTiming` to preserve source cadence.
Neither setting changes the default behavior for existing callers.

These are small generated clips and a pass-through compositor. They do not
replace on-device testing of real camera codecs, long videos, memory pressure,
Metal/Vision processing, visual quality, or Photos saving.

## Failure and cancellation regression coverage

Run only these cases with `EXPORTER_TESTS=lifecycle bash Tests/Regression/run.sh`,
or omit the variable to run both timing and lifecycle checks.

- A compositor deliberately fails after 0.1 seconds. Before this fix the
  exporter returned `cancelled`; after it, the original NSError domain and code
  (`ExporterRegressionCompositor`, `7777`) survive into the completion result.
- Deliberate and repeated cancellation remain cancellation, with one callback.
- Missing asset, missing destination, invalid settings, an existing destination
  file and an invalid destination directory all finish with a failure.
- Completion runs on the main thread exactly once for each case.
- Partial output files are removed; a pre-existing destination is untouched.
- A fresh exporter succeeds after the failure/cancellation cases.

These tests exercise writer setup/start failures, not a disk becoming full
mid-export. They also do not establish safe concurrent reuse of a single
exporter instance; applications should use a new instance for each export.

The failure-reporting change is separate from the opt-in timestamp precision
commit. Consumers can pin the timing commit without adopting lifecycle changes.

## Failure reporting diagnostics and audio format

These run with the lifecycle checks (skipped by `EXPORTER_TESTS=timing`):

- `failureError(...)`'s truth table: a reader or writer failure outranks the
  cancellation `finish()` applies to the other side, and a genuine cancel on
  both sides is still `cancelled`.
- `failureSource` and `cancelRequested` are readable inside the completion
  handler: `"reader"` for the failing compositor, `nil` and `true` for a real
  `cancelExport()`, `nil` and `false` for a setup failure.
- Clips synthesised at runtime with 1, 2, 4 and 6 channel audio (AAC, or LPCM in
  a .mov when the encoder will not take the layout) export to 2-channel AAC.

The multichannel failure only reproduces with iOS encoders; macOS accepts the
wider PCM. Run the suite inside a booted iOS simulator to guard it:
`SIMULATOR_UDID=<udid> bash Tests/Regression/run.sh`.

## Near-end reader failure rescue (2.1.0)

These run with the lifecycle checks. A 10 s h264 + silent AAC mp4 is written with the moov
atom first and then cut to 95% of its bytes, so the reader fails with -11880 / -12551
close to the end.

- Tolerance 0 (the default): the reader failure is reported as before, with no output file.
- Tolerance 2.5: `.completed`, `nearEndRecovery` set with the reader error and the seconds
  missing, and an output that reads back fully and ends at the last written video frame.
- The same file cut to 50%: still a reader failure; it is too far from the end.
- The intact file with tolerance 2.5: success, `nearEndRecovery` nil.

On 2026-11-28 all 40 checks passed on macOS and in an iOS 27.2 simulator.

## Latest local validation

On 2026-09-07 with Xcode 26.6, all 30 cases passed: 22 timing/content cases and
eight lifecycle cases. Exports also compare sampled decoded frame colors, with
tolerance for lossy H.264 compression. The variable-speed case contains five
segments at 0.25x, 0.5x, 1x, 2x and 4x. Audio track duration and frame timing are
checked across that composition.

GitHub Actions runs the suite on pushes and pull requests. A green local run
does not imply the hosted run or physical-device checks have passed.
