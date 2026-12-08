# BOOX Sidecar

An independent Mac-to-BOOX display app with remembered pairing, automatic USB preference with pinned Wi-Fi fallback, and a native Android receiver. Current source supports Note Air4 C and Note Max, with negotiated hardware H.264/HEVC streaming and JPEG compatibility. Native pairing uses protocol 2; video uses an additive version-1 stream. The browser viewer remains an explicit development mode.

## Use the native app

For released binaries, see [installation instructions](docs/INSTALL.md).

1. Open `dist/BOOX Sidecar.app` on the Mac and grant Screen Recording when requested.
2. On first setup, connect the BOOX by USB, enable USB debugging and authorize this Mac.
3. Install the Android app: `./scripts/install-native.sh`.
4. Click **Connect** on the Mac. It creates the BOOX desktop, starts capture, enables encrypted Wi-Fi when available unless explicitly disabled, establishes the USB tunnel and provisions the installed native app.
5. Select **Device → Note Max** for the 13.3-inch tablet, then move windows onto the BOOX desktop using your Mac's display arrangement. Note Max uses 1600 × 1200 logical / 3200 × 2400 native pixels in landscape and 1200 × 1600 logical / 2400 × 3200 native pixels in portrait. Note Air4 C retains 1240 × 930 logical landscape and its larger-UI 620 × 827 portrait mode. The app remembers its position. Use **Left/Right** to choose a new side; if needed, placement moves outside the other displays to avoid overlap. The **Orientation** toggle recreates the desktop in landscape or portrait — rotate the tablet to match.
6. Later, open both apps and click **Connect**. The Android app remembers this Mac. **Auto** prefers USB, falls back to the saved pinned Wi-Fi route, and returns to USB when available. Wi-Fi needs both devices on a reachable network; USB works without Wi-Fi.

Protocol 2 requires updating both apps and pairing again over USB. Pairing survives normal restarts. Both USB and Wi-Fi require TLS and the saved public-key pin; discovery can locate a remembered Mac but cannot pair an unknown Mac.

The Mac stores pairing and TLS credentials under `~/Library/Application Support/BOOX Sidecar/`. **Forget pairing** stops sharing and replaces the pairing credential. Disconnect stops sharing while retaining pairing. Certificates renew automatically without changing the pinned key. See [the protocol](docs/PROTOCOL.md) for transport and pairing details.

The Android app runs fullscreen. Automatic streaming selects a firmware-declared hardware decoder supporting the current size/profile at 60 FPS, tries H.264 then HEVC, and falls back to native JPEG if unavailable. **Video / JPEG…** also offers explicit codec selection and JPEG compatibility. Display selection is local to the Mac. Optional tap/scroll requires the Mac's separate input opt-in, Accessibility permission, and the current capture session.

## Resolution, video and refresh

**Note Max** has a 3200 × 2400 monochrome screen. Select its device profile on the Mac for native resolution and grayscale defaults. **Note Air4 C** has 2480 × 1860 monochrome / 1240 × 930 color resolution; its existing profile remains the default.

Native capture stays at a **60-FPS ceiling**. ScreenCaptureKit can emit fewer complete frames for unchanged content. Video uses VideoToolbox hardware encoding, real-time settings, no frame reordering, 8-bit NV12 buffers and a configurable **4–80 Mb/s** target (20 Mb/s initially). Grayscale conversion happens before encoding, preserving full-resolution luminance and avoiding transmitted color detail. Android decodes directly to a texture Surface, preserving aspect ratio and touch mapping.

The receiver checks actual hardware decoder capabilities, including dimensions, profile/level, rate and bitrate. A slow stream bounds pending work and recovers at a keyframe. Capture stop, source changes and pairing revocation cancel video just like JPEG/input. No custom adaptive-FPS controller, tile protocol or automatic BOOX waveform changes are included.

JPEG is encoded on demand for compatibility clients. The **JPEG FPS** and JPEG quality controls apply to this path, while native capture continues at 60 FPS. Note Max presets use:

| Preset | Landscape / portrait width | Grayscale | JPEG quality |
| --- | --- | --- | --- |
| Speed | 1600 / 1200 | Yes | 0.80 |
| Balanced | 3200 / 2400 | Yes | 0.90 |
| Sharp text | 3200 / 2400 | Yes | 0.95 |

The video bitrate control applies independently. Existing Air4 C landscape presets retain 1240/color/0.60 for Speed, 1240/color/0.78 for Balanced and 2480/grayscale/0.88 for Sharp text.

**60 capture FPS is not 60 visible E Ink updates per second.** BOOX firmware/BSR controls physical refresh. Existing explicit refresh-mode selection, readback and E Ink Center fallback are preserved; a full-frame video update does not necessarily cause a clearing panel refresh.

Software validation includes native H.264/HEVC GPU grayscale conversion and hardware encoding in both Note Max orientations on an M4 Max, framing/recovery and pinned TLS tests. A connected Note Max is still required to verify decoder/Surface behavior, text quality, latency, ghosting and battery. See [video hardware findings](docs/VIDEO-HARDWARE.md) and [hardware acceptance](docs/HARDWARE-TEST.md).

## Build

Mac: macOS 15+ and Swift Command Line Tools.

```sh
./scripts/build-mac.sh
open 'dist/BOOX Sidecar.app'
```

The build creates and reuses a local self-signed `BOOX Sidecar Dev` identity in the login keychain. Set `BOOX_SIGN_IDENTITY` to an existing certificate name or SHA-1 to use another identity, including an Apple Development certificate. Keeping the same identity preserves the app's code-signing identity across rebuilds; switching identities may require Screen Recording and Accessibility approval again.

For CI or an ad-hoc build, use `BOOX_SIGNING=adhoc ./scripts/build-mac.sh`. Signing failures stop the build; there is no automatic ad-hoc fallback. See [installation details](docs/INSTALL.md) for the first-signing prompt.

For automatic setup on launch:

```sh
open 'dist/BOOX Sidecar.app' --args --extended --wireless
```

Android: the project-local bootstrap downloads checksum-verified official JDK17, Gradle8.9, Android Platform35 and Build Tools35 archives. It does not change global Java or Android settings.

```sh
python3 scripts/bootstrap-android.py
sh android/build.sh
./scripts/install-native.sh
```

See [Android build and connection details](android/README.md). The Mac app uses local development signing and the APK is debug-signed; these are not notarized/production-store releases.

## Tests and known limits

```sh
./scripts/test.sh
```

Requires the build tools above, Node.js 22+, and Python 3. Use `--suite browser|mac|android` for one platform or `--gui` for host smoke tests in an interactive macOS desktop session. Use `--device` with an authorized Android device/emulator for component authorization tests (`ANDROID_SERIAL` selects a device); these install and remove separate test-only packages.

The [validation results](docs/VALIDATION.md), [hardware checklist](docs/HARDWARE-TEST.md), and [Note Max plan](docs/NOTE-MAX-PLAN.md) distinguish software checks from pending device acceptance. The [historical plan](docs/PLAN.md) records earlier releases.

- Native virtual-display creation uses undocumented CoreGraphics interfaces isolated in an Objective-C target. It is experimental and may break with a macOS update. References/licenses are in [THIRD_PARTY_NOTICES.md](macos/THIRD_PARTY_NOTICES.md).
- Pressure-sensitive pen, palm rejection, audio, clipboard and keyboard forwarding remain future work.
- Wi-Fi requires a route between tablet and Mac; guest/client-isolated networks can prevent it.
- Video bounds raw frames, codec submissions and stream sends; JPEG clients retain latest-frame semantics. Static screens may produce fewer frames than the capture ceiling.
- The normal USB TLS listener binds only to loopback on 8787. Wi-Fi uses a separate TLS listener on 8788. Both use SHA-256 public-key/SPKI pinning and bearer authentication. No cloud relay, external viewer assets, telemetry, or system-wide TLS bypass.
- Replacing the Mac TLS key, resetting its installation identity, or forgetting pairing requires pairing the Android app again. Stop capture or quit the host to end sharing.

## Development browser and troubleshooting

`./scripts/connect-usb.sh` creates the USB tunnel and opens the native app. For browser development, launch the Mac executable with `--development-browser`, then use `./scripts/connect-usb.sh --development-browser`. This mode uses loopback HTTP and a disposable token printed at launch or available through **Copy browser link**. It can capture a locally selected real display, but never loads native pairing credentials or enables native provisioning, Wi-Fi, or discovery. It is intentionally insecure development transport and cannot control BOOX hardware refresh modes. `--demo` continues to provide synthetic frames without capture or input. `--lan` is unsupported.

Run `./scripts/doctor.sh` for basic diagnostics. If ADB reports unauthorized, accept the prompt on the BOOX. If no device appears, reconnect a data cable and keep the device unlocked. A repeated USB 'device not responding' error can require restarting the tablet before installation; that is independent of the display-streaming code.

If the BOOX freezes newly installed apps, unfreeze **BOOX Sidecar** in its app management settings. A disabled app can misleadingly appear as “Activity does not exist” during pairing. If macOS rejects capture after changing the app's signing identity, remove its old entry and add the exact current `dist/BOOX Sidecar.app` under Screen & System Audio Recording, then quit and reopen it.
