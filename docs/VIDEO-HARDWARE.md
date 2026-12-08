# Video hardware investigation

Checked 2026-12-08 for the Note Max video-streaming proposal.

## Findings

The connected Mac supports native-size hardware H.264 and HEVC encoding in
both orientations. Note Max hardware decoding at those sizes is not yet
verified: ADB currently reports no connected Android device, and the official
BOOX specifications do not identify the exact chipset or video decoder limits.

Working chipset assumption, based on the user's subsequent research:
Qualcomm Snapdragon 855 (7 nm), paired with Adreno 640. This is consistent with
published Snapdragon 855 specifications and is sufficient to guide the design;
actual device properties and codec negotiation will confirm firmware behavior.

| Codec | Mac hardware encoding at 3200 x 2400 | Mac hardware encoding at 2400 x 3200 | Note Max native hardware decoding |
| --- | --- | --- | --- |
| H.264 AVC | Verified with synthetic frames | Verified with synthetic frames | Requires device query and decode test |
| H.265 HEVC | Verified with synthetic frames | Verified with synthetic frames | Requires device query and decode test |

H.264 remains the first interoperability candidate, with HEVC as the alternate
to compare for efficiency and text quality. The Snapdragon 855 hypothesis
strengthens the case for using hardware video. Runtime codec capabilities
determine supported profiles, frame shapes, and rates.

## Published Note Max information

The [official BOOX launch article](https://shop.boox.com/blogs/news/meet-boox-note-max)
confirms a 2.8 GHz octa-core CPU, 6 GB RAM, Android 13, and BSR. It does not
name the system-on-chip or publish H.264/HEVC profiles, levels, decoder frame
shapes, or throughput. The product page returned HTTP 429 during this review;
the official launch article was accessible.

[New Atlas](https://newatlas.com/mobile-technology/boox-note-max-eink-carta-1300/)
identifies the processor vendor as Qualcomm, but does not identify the exact
chipset. Secondary pages giving conflicting CPU/screen specifications were
excluded. BOOX itself has not confirmed the chipset in the sources reviewed;
use the user's Snapdragon 855/Adreno 640 report as the working assumption.

[Published Snapdragon 855 specifications](https://www.cnx-software.com/2018/12/06/qualcomm-snapdragon-855-specifications-published/)
and [the launch coverage](https://9to5google.com/2018/12/05/qualcomm-snapdragon-855-specs/)
corroborate Adreno 640 and explicitly describe hardware HEVC/H.265 and VP9
decoding. H.264/AVC is also the expected interoperability target for this
platform; native size/profile/rate support remains a device capability check.
Adreno 640 handles graphics; video decoding uses the platform's dedicated
media hardware rather than relying on GPU shaders alone.

The [Android supported-formats documentation](https://developer.android.com/media/platform/supported-formats)
lists H.264 and HEVC support for versions predating Android 13. This establishes
reasonable codec candidates, not hardware execution or native-resolution
performance on the Note Max. Software codecs do not satisfy the intended
hardware path.

## Native size and codec levels

Both orientations contain 7,680,000 luma samples. For H.264, both contain
30,000 16 x 16 macroblocks. Their nominal level requirements are:

| Native frame rate | H.264 minimum level by frame-size/sample-rate limits | HEVC minimum level by frame-size/sample-rate limits |
| --- | --- | --- |
| 30 FPS | 5.1 | 5.0 |
| 60 FPS | 5.2 | 5.1 |

These calculations do not establish hardware support. Profile, bitrate/tier,
buffer/reference limits, alignment, vendor size restrictions, and achievable
performance must also be compatible. A "4K" decoder claim alone does not
guarantee native 3200 x 2400 or 2400 x 3200 support.

Native Note Max frames have about 7.4% fewer pixels than 3840 x 2160 UHD, so
pixel count alone presents no obvious obstacle for a suitable 4K-class decoder.
This comparison does not override vendor frame-shape or rate limits.

Level-table references:
[H.264](https://en.wikipedia.org/wiki/Advanced_Video_Coding#Levels) and
[HEVC](https://en.wikipedia.org/wiki/High_Efficiency_Video_Coding#Tiers_and_levels).

## Actual Mac encoder probe

Host: Apple M4 Max; macOS 27.2; Swift 6.1.2.

```sh
swift scripts/probe-video-encoders.swift
```

The script requires hardware encoding, generates eight synthetic NV12
grayscale frames per codec/orientation, and discards the compressed output.
It does not capture a screen, save video, or connect to the tablet.

For all four cases:

- Hardware-required session creation, preparation, frame submission, and
  completion succeeded.
- VideoToolbox reported hardware acceleration.
- Eight frames were encoded, without callback/submission errors.
- Real-time encoding, no frame reordering, expected 60 FPS, 20 Mb/s target
  bitrate, and the requested H.264 High/HEVC Main auto-level profile were
  accepted.
- `MaxFrameDelayCount=1` was rejected with `kVTPropertyNotSupportedErr`
  (`-12900`). It must not be treated as a universally available latency knob.

The 60-FPS property is an expected-cadence hint. Eight easy synthetic frames
do not prove sustained 60 FPS on editor/scrolling content, end-to-end latency,
quality, or battery savings. H.264 High acceptance on the Mac also does not
establish that profile's support on the tablet.

## Remaining Note Max check

Once connected over authorized USB, the read-only firmware probe is:

```sh
python3 scripts/probe-android-codecs.py
```

Use `--serial DEVICE_SERIAL` when multiple devices are attached. It reads
manufacturer/model, SoC/board properties, Android/firmware version, and decoder
declarations from narrowly scoped codec XML files. It does not install an app
or modify settings. XML declarations can supplement, not replace, runtime
capability checks.

The Android receiver must query `MediaCodecList` for `video/avc` and
`video/hevc`, then inspect:

- `isHardwareAccelerated()` / `isSoftwareOnly()` and the selected codec name.
- Advertised profiles/levels and low-latency feature availability.
- `VideoCapabilities.isSizeSupported()` and
  `areSizeAndRateSupported()` for both orientations at 30 and 60 FPS.
- Width/height alignment, bitrate range, and achievable performance data when
  supplied by the vendor.

References: [MediaCodecInfo](https://developer.android.com/reference/android/media/MediaCodecInfo)
and [VideoCapabilities](https://developer.android.com/reference/android/media/MediaCodecInfo.VideoCapabilities).
The documented size/rate range is not itself a performance benchmark.

Finally configure the selected hardware decoder and decode a native synthetic
stream into a Surface, then test real coding/scrolling workloads. Record the
codec, actual output shape/crop, timing, recovery behavior, and BOOX panel
response. Retain a compatible fallback if the native hardware path is absent.

## Implementation verification

The source v0.5.0 `VideoEncoder` additionally passes GPU conversion and initial
sync-frame encoding checks for both native shapes with H.264 Main and HEVC Main.
Unlike the earlier direct-NV12 probe, this test starts with colored BGRA frames
and exercises the app's Core Image grayscale path. Run
`sh macos/Tests/run-helper-tests.sh --hardware` on suitable Mac hardware.
Actual Note Max decoding and sustained workload measurements remain pending.
