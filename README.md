# PrismHDR

Native macOS 27 HDR capture viewer for the **Elgato 4K X** (and any UVC capture card), built with Swift 6.4, SwiftUI Liquid Glass, Metal, AVFoundation, and IOKit.

## Highlights

- **True HDR10 / HLG / SDR Pipeline** — Low-latency decoupled capture mailbox + `CAMetalDisplayLink` presentation with extended linear EDR and native ST.2084 PQ output, BT.2390 tone mapping, mip-guided shadow-aware debanding, CAS sharpening, and 16-bit HDR PNG / TIFF snapshots.
- **Direct Elgato 4K X Hardware Telemetry** — Reads live HDMI timing, CTA-861 DRM/AVI/SPD/VTEM InfoFrames, VRR state, and hardware HDR→SDR tone-mapping status directly over USB EP0 control transfers (`CElgatoUSB`), cleanly restoring card tone mapping on quit.
- **Native macOS 27 Liquid Glass Interface** — Auto-hiding Liquid Glass top bar with zero-displacement morphing capsules, physical water-refraction & HDR specular transition between Standby and Live capture, real-time Calibration inspector (`I`), Split SDR/HDR compare (`⌘1`), and false-color luminance heatmap (`⌘2`).
- **Demo Mode (`--demo`)** — Built-in 60 fps synthetic ST.2084 PQ BT.2020 HDR10 capture generator so you can preview every control and transition without a capture card connected.

## Requirements

- macOS 27.0+ (Apple Silicon recommended)
- Xcode 27.2+ with the Metal Toolchain component (`xcodebuild -downloadComponent MetalToolchain`)

## Building & Running

```bash
# Build & sign build/PrismHDR.app (includes precompiled default.metallib & Liquid Glass Assets.car)
./scripts/build-app.sh release

# Launch the app
open build/PrismHDR.app

# Launch in simulated HDR10 live mode (press ⇧⌘D to simulate disconnect/connect)
open build/PrismHDR.app --args --demo

# Read-only hardware probe for a connected Elgato 4K X
./build/PrismHDR.app/Contents/MacOS/PrismHDR --probe-elgato

# Run all unit + GPU shader tests
swift test
```

## License

Released under the [MIT License](LICENSE).
