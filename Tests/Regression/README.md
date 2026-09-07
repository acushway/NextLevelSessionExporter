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
