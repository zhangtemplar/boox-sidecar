# Note Max support and performance plan

Status: core software implemented; physical Note Max acceptance remains pending.
The discussion and proposed sequence below record design context.
Repository reviewed at `892190e` (v0.4.1). Prepared 2026-12-08.

Discussion update: keep capture running at a fixed full-rate ceiling (60 FPS
for the current 60-Hz virtual display). Use standard hardware codec controls
for rate control, latency, and quality in the first video implementation;
defer a custom adaptive-FPS/feedback controller. Evaluate hardware video early
and exploit monochrome input while preserving hardware codec compatibility.

Hardware investigation: [VIDEO-HARDWARE.md](VIDEO-HARDWARE.md) records verified
native H.264/HEVC hardware encoding on the M4 Max and the remaining Note Max
decoder check. No Android device is currently connected for that check.
Use the user's reported Snapdragon 855 / Adreno 640 identification as the
working chipset assumption; confirm actual codec support through runtime
negotiation rather than delaying implementation for chipset identification.

## Implementation result

Implemented a persisted Note Max/Air4 C device selector, native Note Max
landscape/portrait geometry, fixed 60-FPS ScreenCaptureKit capture, GPU grayscale
conversion into NV12, hardware H.264/HEVC encoding, an authenticated persistent
TLS video stream, runtime Android hardware decoder selection, asynchronous
Surface decoding, reference-safe bounded stream recovery, and JPEG fallback.
Bitrate and JPEG-only settings have separate controls. Screen/CPU wake locks are
scoped to active sharing or authenticated host-sleep recovery. Existing pairing,
input consent, device refresh controls and development-browser isolation remain.

Automated checks cover native GPU conversion/encoding on M4 Max, stream framing,
slow-subscriber recovery, authority revocation, real pinned TLS video,
Android build/lint, existing input/connection helpers, browser regressions and
synthetic packaged-host smoke tests. See [VALIDATION.md](VALIDATION.md).

Physical decoding, BSR/Surface behavior, visible latency, text quality and battery
require the Note Max. Custom FPS controllers, lossless patches and automatic
panel-waveform/full-refresh changes remain deferred as discussed.

## Intended use

Use the BOOX Note Max as an independent Mac display for an editor, terminal,
documents, and typing. Prioritize readable small text, prompt updates after a
keystroke or scroll, and low work while the desktop is unchanged.

Planning assumptions pending discussion:

- The keyboard and mouse connect to the Mac. Typing on a keyboard connected to
  the BOOX would require separate keyboard forwarding work.
- Prefer USB, preserving the existing pinned Wi-Fi fallback.
- Keep Note Air4 C support and existing pairing/security behavior.
- Hardware latency, waveform quality, and battery measurements require an
  actual Note Max; software checks alone cannot establish those results.

## Repository findings

The current pipeline is:

```text
Mac virtual display or locally selected display
  -> ScreenCaptureKit
  -> Core Image resize/grayscale and full-frame JPEG
  -> latest encoded frame on the Mac
  -> authenticated, pinned TLS over ADB reverse or Wi-Fi
  -> Android polling and bitmap decoding
  -> one pending bitmap and one displayed bitmap
  -> Canvas and the BOOX panel
```

Relevant components:

| Area | Files | Current behavior / constraint |
| --- | --- | --- |
| Display geometry | `macos/Sources/VirtualDisplayKit/VirtualDisplayKit.m` | Air4 C geometry: landscape 1240 x 930 logical / 2480 x 1860 HiDPI; portrait 620 x 827 logical / 1240 x 1654 HiDPI. Private CoreGraphics APIs are isolated here. |
| Capture and encoding | `macos/Sources/BooxSidecar/ScreenCapture.swift` | Encodes each complete capture callback synchronously on the capture queue; capture queue depth is 3. Incomplete/idle callbacks are already ignored. |
| Settings and frame publication | `macos/Sources/BooxSidecar/HostModel.swift` | Width is limited to 2480; all presets request 60 FPS. Each settings change restarts capture. Encoded callbacks create main-actor tasks. |
| Transport | `macos/Sources/BooxSidecar/HTTPServer.swift`, `android/app/src/main/java/local/boox/sidecar/PinnedClient.java` | Latest JPEG GET returns immediately with a frame or 204. TLS connections are reused; TCP no-delay is already enabled on the host. |
| Receive and decode | `android/app/src/main/java/local/boox/sidecar/MainActivity.java` | One frame/network/decode worker, separate ordered input worker, and one pending UI bitmap. Polls up to the requested FPS even when the host has no new frame. Width choices/defaults assume Air4 C. |
| Drawing and input | `android/app/src/main/java/local/boox/sidecar/FrameView.java` | Preserves aspect ratio and maps touches within image bounds. Each new bitmap invalidates the view; displayed bitmap allocation/retirement needs measurement. |
| Power | `MainActivity.java` | Holds a partial CPU wake lock while resumed and a screen wake lock unless the host is asleep. Releases locks on pause; host sleep retains the last image and reduces polling. |
| BOOX refresh | `android/app/src/main/java/local/boox/sidecar/BooxRefresh.java` | Optional public reflection, explicit mode selection, readback, and manual fallback. API inspection was performed on Air4 C firmware, not Note Max. |
| Benchmarks | `scripts/benchmark-stream.py` | Measures transport, repeatedly requesting `after=-1`; can download the same frame repeatedly. Excludes Android decode/draw and physical panel latency. |

The current latest-frame and pending-bitmap bounds are useful foundations. They
do not establish that capture callbacks, encoding, allocation, and UI publication
are all bounded under sustained load.

Some release/validation documentation describes older releases. Existing
hardware checkmarks do not establish Note Max or current-source acceptance.

## Hardware implications

Use the user's supplied Note Max specifications as the planning reference:
13.3-inch monochrome panel, 3200 x 2400 pixels at 300 ppi, octa-core CPU with BSR,
6 GB RAM, 128 GB storage, Wi-Fi, Bluetooth 5.0, rotation sensor, capacitive touch,
and pressure-sensitive stylus. There is no front light.

- Native landscape is 3200 x 2400; native portrait is 2400 x 3200. Both contain
  7.68 million pixels, about 66% more than the Air4 C monochrome panel.
- A natural 2x HiDPI desktop is 1600 x 1200 logical in landscape and 1200 x 1600
  logical in portrait. Preserve an explicit larger-UI option if needed; do not
  carry over the Air4 C's unusually small portrait desktop automatically.
- Native ARGB_8888 bitmap storage is approximately 30.7 MB per bitmap, excluding
  compressed responses, decoder buffers, and GPU copies. The existing 8-million
  decoded-pixel limit can fit native Note Max frames in either orientation, but
  boundary behavior needs tests.
- Grayscale is the appropriate default. Syntax highlighting should remain
  distinguishable by luminance and editor font/style choices; a grayscale
  stream cannot preserve distinctions between equally bright colors.
- BSR does not imply a guaranteed numerical panel refresh rate or an accessible
  SDK control. Confirm available public APIs on the installed firmware.
- BOOX firmware/BSR owns physical panel updates. A full-frame JPEG or Canvas
  redraw is not necessarily a full-screen clearing waveform. App-level image
  patches would optimize capture/encoding/transport/decoding independently of
  the firmware's physical partial/full-refresh policy.
- Confirm the Android/BOOX firmware version, usable app viewport, USB link
  behavior, and Wi-Fi conditions during device validation. Do not infer these
  from the CPU, RAM, or Bluetooth specifications.

The supplied BOOX product URL was attempted during review and returned HTTP
429. No additional product specifications have been treated as verified.

## Proposed implementation sequence

### 1. Add Note Max geometry and device profiles

- Add a persisted, local Mac device selector for Note Air4 C and Note Max.
  Device choice determines virtual-display geometry and preset dimensions.
  Keep shared-source selection under local Mac control.
- Parameterize the Objective-C adapter with validated geometry and physical
  size instead of embedding Air4 C dimensions. Recreate the virtual display
  when device/orientation changes, preserving placement and session safety.
- Make Note Max landscape/portrait streams capable of 1:1 native pixels, with
  a separately understood logical desktop scale. Fullscreen/insets/rotation
  must not introduce accidental stretching or downsampling.
- Extend host settings validation, saved-setting bounds, Android controls,
  demo generation, and development viewer choices to support width 3200.
- Detect the Android device model and screen capability for useful defaults
  and diagnostics, with a manual fallback. Detection must not repeatedly
  overwrite user choices or the host's saved configuration.
- Retain grayscale-capable full-frame JPEG transport for the initial device
  baseline. Keep the current protocol/pairing contract; additive capabilities
  should tolerate older clients where their supported dimensions allow it.

Acceptance: correct logical/native geometry in both orientations, a native
3200 x 2400 or 2400 x 3200 decode without unintended sampling, correct touch
mapping including letterboxes, and unchanged Air4 C behavior.

### 2. Measure the Note Max baseline

- Instrument host capture/encode/publish timing and Android transfer/decode/
  UI-handoff/draw timing with bounded aggregate statistics.
- Record requested, encoded, received, and drawn frame counts separately,
  frame bytes, skipped/coalesced work, and allocation/GC behavior.
- Use monotonic clocks for durations. Do not subtract unsynchronized Mac and
  Android timestamps to claim end-to-end latency; estimate any cross-device
  frame age with a documented clock-offset/error bound.
- Update the benchmark to support normal `after=lastFrameID` operation and
  204/idle accounting. Retain repeated-latest requests as an explicitly named
  transport stress mode.
- Use repeatable workloads: static document, typing into an editor/terminal,
  scrolling a document/code file, cursor blinking, and window movement.
- Measure physical keystroke/scroll-to-visible latency with an external
  camera. Record panel mode independently from stream settings.

Acceptance: a reproducible baseline at native resolution over USB and Wi-Fi,
with median/p95 timing, traffic, CPU/memory, and firmware/panel-mode context.

### 3. Evaluate hardware video and implement a bounded real-time pipeline

Preferred video candidate:

```text
ScreenCaptureKit at fixed 60-FPS capture ceiling
  -> bounded latest raw frame
  -> encoder-compatible grayscale YUV buffer
  -> VideoToolbox hardware H.264 encoder
  -> persistent authenticated, pinned TLS stream
  -> Android MediaCodec hardware decoder
  -> low-latency presentation to a Surface
  -> BOOX firmware/BSR physical panel updates
```

- Keep ScreenCaptureKit running at the full capture ceiling throughout an
  active sharing session; codec/delivery tuning must not change capture rate or
  restart capture. The OS may naturally emit fewer complete frames on a static
  desktop. Do not manufacture duplicate capture frames to maintain 60 FPS.
- Query VideoToolbox encoder support and Android MediaCodec capabilities
  for native 3200 x 2400 and 2400 x 3200, profile/level, alignment, and supported
  rates. A generic "4K" claim does not establish either native frame shape.
  Verify actual hardware execution, not just codec enumeration.
- Compare low-latency H.264 against the native JPEG baseline early. Evaluate
  HEVC if H.264 native support or efficiency is insufficient and both devices
  support suitable hardware paths.
- Configure real-time encoding, disable frame reordering/B-frames, bound
  encoder/decoder buffering, and use low-latency decoder features when the
  device supports them. Compare direct Surface output against Canvas rendering
  on actual BOOX firmware for refresh behavior, aspect ratio, and input mapping.
- Use supported encoder bitrate/rate-control/latency properties and decoder
  low-latency controls. Defer custom adaptive FPS, congestion estimation, and
  receiver-feedback tuning. Codec controls still need capability checks and
  safe defaults: expected frame rate is a cadence hint, and codec rate control
  does not automatically solve network congestion or application queue growth.
- Preserve the existing TLS pinning, bearer authentication, input consent,
  and source/session revocation model. Use an explicitly negotiated/versioned
  streaming contract with bounded packet sizes, codec configuration, sequence
  IDs, timestamps, sync-frame indication, and recovery behavior. Do not send a
  video bitstream under the existing JPEG response contract.
- If basic overload handling must skip work, skip raw frames before encoding.
  Preserve all
  required encoded reference frames; arbitrary dropping of H.264/HEVC packets
  can break subsequent decoding. If falling behind, request/resume from a sync
  frame or reset the stream under an explicit recovery policy.
- Let the low-latency decoder/presentation path handle normal output cadence.
  Preserve decoding of required references when omitting obsolete presentation.
  Rendering-only throttling does not eliminate decode cost.
- Separate capture ingestion from encoding with a bounded latest raw-frame
  handoff. Coalesce obsolete samples under overload without introducing a
  custom frame-rate policy or a queue of old captured frames.
- Bound publication to the UI/main actor as well as raw/decoded queues. All
  callbacks/results carry the current source/session generation.
- Respect ScreenCaptureKit's existing status/change information. Add exact
  unchanged-content suppression only where measurement demonstrates repeated
  equivalent complete frames; never suppress small text edits via an
  approximate hash, threshold, or incorrect dirty-rectangle interpretation.
- Delivery-rate changes leave capture running. Update encoder settings where
  safe; source/geometry changes still invalidate old sessions.
- Feed actual complete capture samples with correct timestamps to the codec;
  keep native resolution stable. Record timing diagnostics without using them
  to drive a custom FPS controller in the first implementation. Software
  timings do not measure the panel's physical refresh rate.
- Preserve first-update latency after idle by retaining full-rate capture and
  immediately scheduling the first new frame for encoding/delivery. Preserve
  decoder references across idle where safe and request a fresh sync frame
  after reconnect, reset, or other reference loss.
- Measure bitmap churn and introduce reuse only with safe ownership across
  decoding, UI drawing, and GPU use. Do not recycle a bitmap still being drawn.
- Keep JPEG as a compatibility/diagnostic fallback. If useful for that path,
  add an opt-in, bounded long-poll frame endpoint with waiter/session cleanup;
  do not make a polling redesign a prerequisite for the video evaluation.

Acceptance: bounded memory/work under a deliberately slow receiver; no old
frames after source/session changes; prompt delivery of the first update after
idle; lower idle requests/CPU; and improved or unchanged typing p95 latency
compared with the same-resolution baseline.

For a truly unchanged desktop, target no duplicate frame transfers and no
recurring frame encoding beyond explicitly justified codec maintenance or
recovery. A persistent video stream should need only infrequent control/
liveness traffic at idle. A long-poll JPEG fallback can target roughly 1-2
frame requests/second instead of 60. Cursor blinks and other actual changes
are valid updates, not idle duplicates.

### 4. Tune text quality and power behavior

Use a native-resolution grayscale video configuration first, with full-rate
capture and codec-supported real-time settings. Calibrate bitrate/quality for
small editor text; avoid adding FPS presets or an adaptive-rate controller
before the hardware-video baseline. JPEG settings remain fallback-specific.

- Convert to grayscale on the Mac before encoding. A monochrome panel alone
  cannot save transmitted color information if the encoder still receives
  colored input.
- Prefer standard hardware-compatible 8-bit 4:2:0 input (typically NV12):
  native-resolution luma, with Cb/Cr held at neutral chroma. Constant chroma
  should encode cheaply while preserving native luma detail. Actual bitrate
  savings depend on content and rate control; do not promise a fixed fraction.
- Keep grayscale intensity levels for text antialiasing and images; do not
  turn the stream into binary black/white or pre-dither it. BOOX firmware can
  map decoded grayscale to the physical panel.
- Match color range/matrix metadata throughout capture, encoding, and decode
  so blacks, whites, and contrast remain correct. Avoid silently mixing full-
  and limited-range YUV.
- True 4:0:0 monochrome bitstreams are an optional capability experiment, not
  the default. Do not sacrifice hardware encoding/decoding compatibility to
  eliminate chroma planes that already compress to very little data.
- Use encoder-compatible capture/conversion formats, GPU conversion and
  pooled buffers where practical, and direct Surface decoding. Avoid per-frame
  RGB bitmap round trips. NV12 is approximately 11.5 MB per native frame versus
  30.7 MB for BGRA before padding/copies; this memory-format benefit also
  applies to color video and is not uniquely a monochrome saving.
- Preserve native text without extra resize stages. Compare JPEG and video
  compression artifacts, grayscale gradients, thin strokes, and small editor
  fonts using representative screenshots and the physical panel. For a
  grayscale stream, chroma subsampling is less relevant than luma fidelity.
- Compare lossless text frames/patches only if video and high-quality JPEG
  cannot meet the desired text quality. Larger lossless full frames can worsen
  transfer latency and power despite better pixel fidelity.
- Keep BOOX waveform selection explicit, with capability probes/readback and
  manual E Ink Center fallback. Test quality-oriented modes for reading and
  faster modes for typing/scrolling on Note Max. Stream presets alone must not
  silently change firmware refresh settings.
- Leave automatic physical partial/full-refresh decisions to BOOX firmware
  for the first implementation. Codec/delivery tuning must not issue
  clearing refreshes or repeatedly change the firmware's waveform mode.
- Retain a supported manual full-refresh action and evaluate ghosting over a
  sustained session. Do not schedule flashing full refreshes while typing
  without user intent and device evidence.
- Audit wake locks by connection/capture state. Keep the monitor responsive
  during an active session; release unnecessary locks when disconnected or
  backgrounded, and verify host/tablet sleep-wake recovery. A partial CPU lock
  may still be needed for specific firmware recovery paths.
- Keep screen-on behavior explicit. No front light means a brightness slider
  is not an appropriate Note Max battery optimization. Do not equate the
  existing Android wake-lock name with a physical front-light power load.

Acceptance: readable native small text, explicit quality/speed choices,
measured lower idle work and mixed-session energy use, and no regression in
sleep/wake or connection recovery. USB charging must be accounted for when
measuring battery; percentage changes while plugged in are not a useful draw
comparison.

### 5. Consider partial updates after measurement

Small edits and cursor blinks currently require full-frame JPEG encode,
transfer, and bitmap decode. If those costs remain material after the bounded
pipeline changes, implement negotiated dirty-region/tile updates as a separate
reviewable stage.

That stage needs a full-frame baseline, base-frame/session IDs, strict region
and byte limits, bounded assembly, explicit recovery after a missed base,
reconnect/resize resynchronization, and a full-frame fallback for large changes
such as scrolling. Lossless text patches are a candidate for retaining glyph
edges while reducing transferred pixels. Canvas partial invalidation does not
by itself prove that BOOX performs a partial physical panel update.

Video codecs already exploit spatial/temporal changes. Implement custom image
tiles only if measurements demonstrate an advantage over the hardware-video
path for text quality, latency, or energy. Any incompatible wire change needs
version/capability handling rather than being hidden inside protocol 2.

## Validation and completion

Automated checks should exercise substantive boundaries and races:

- Device/orientation geometry, saved-setting migration, width validation, and
  native decode limits in both orientations.
- Long-poll immediate delivery, idle timeout, waiter bounds, cancellation,
  slow-client behavior, and session/source revocation.
- Latest-only encoding/publication, first update after idle, no approximate
  suppression of small text changes, and safe bitmap ownership.
- Fixed-rate capture independent of codec settings, codec capability negotiation,
  bounded reference/decode queues, sync-frame recovery, and decoder/Surface
  recreation after rotation, reconnect, sleep, or capture-session changes.
- Grayscale luma/chroma conversion, color-range consistency, native text
  fidelity, and actual hardware decode in both orientations.
- Existing TLS pinning, pairing, input consent/order, USB/Wi-Fi recovery,
  and development-viewer behavior.

Run the repository's Mac, Android JVM/socket, Android build/lint, and browser
suites as appropriate, plus device component tests when available. Update
README/protocol documentation and add current Note Max results to the hardware
checklist without overwriting historical Air4 C evidence.

Physical acceptance should compare the same resolution, content, and panel
mode before/after optimization:

- USB and Wi-Fi typing/scrolling median and p95 visible latency.
- Fine text/terminal quality, rotation, fullscreen, and touch mapping.
- Ghosting and manual refresh behavior during a 30-60 minute mixed session.
- Tablet CPU, memory/GC, traffic, and battery/energy, with USB charging and
  radio/network conditions controlled or recorded.
- Host sleep/wake, tablet background/resume, disconnect/reconnect, and safe
  capture revocation.

Numeric panel-latency and battery promises should follow the baseline. The
software completion gate is native support plus verified bounded/idle-aware
behavior; physical performance acceptance remains separately recorded if a
Note Max is unavailable.

## Review environment

- Clean checkout before this plan; no `AGENTS.md` was found in the repository
  inventory or the checked workspace ancestors.
- All Mac helper test groups passed: pairing/USB helpers, provisioning backoff,
  display placement, TLS/authority/socket behavior, and input handling.
- Browser suite was attempted but could not run because `node` is not on PATH.
- Project-local Android JDK/Gradle/SDK are absent; Gradle is not on PATH. Android
  build/lint and JVM suites were not run during this planning review.
- macOS reports 27.2; Swift reports 6.1.2. Virtual-display hardware/runtime
  compatibility on this OS has not been established by the helper tests.

## Discussion decisions

1. Mac-connected keyboard/mouse, or keyboard forwarding from BOOX?
2. USB priority, Wi-Fi priority, or equal weighting?
3. Note Max available for physical validation, and on which connection?
4. Evaluate native hardware video early with fixed full-rate capture, standard
   codec rate/latency/quality controls, grayscale NV12 input, and BOOX-managed
   panel refresh; defer custom adaptive FPS and image-patch protocols?
