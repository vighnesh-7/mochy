<div align="center">

  <img src="docs/images/app-icon.png" width="128" height="128" alt="Mochy App Icon" />

  # Mochy

  ### The fluid Dynamic Island & productivity shelf for macOS.

  [![macOS](https://img.shields.io/badge/macOS-14.0%2B%20%7C%20Sonoma%20%26%20Sequoia-black?style=for-the-badge&logo=apple&logoColor=white)](https://apple.com/macos)
  [![Architecture](https://img.shields.io/badge/Architecture-Apple%20Silicon%20(arm64)-007AFF?style=for-the-badge)](https://apple.com)
  [![Language](https://img.shields.io/badge/Swift-6.0%20%2F%20SwiftUI-F05138?style=for-the-badge&logo=swift&logoColor=white)](https://swift.org)
  [![License](https://img.shields.io/badge/License-MIT-green?style=for-the-badge)](LICENSE)

  <p align="center">
    Mochy transforms the MacBook camera notch and external display bezels into a responsive, living Dynamic Island.<br/>
    Keep live activities in your peripheral vision, park files on the fly, search clipboard history, launch meetings, and control media, all without switching windows or breaking flow.
  </p>

  <p align="center">
    <a href="#features">Features</a> •
    <a href="#dock-accessories">Dock Accessories</a> •
    <a href="#global-key-shortcuts">Shortcuts</a> •
    <a href="#building-from-source">Build & Run</a> •
    <a href="#architecture--privacy">Privacy</a>
  </p>

  <br/>

  <img src="docs/images/island.png" alt="Mochy Expanded Island" width="880" />
  <br/>
  <img src="docs/images/calendar.png" alt="Mochy Calendar Panel" width="880" />
  <br/>
  <img src="docs/images/shelf.png" alt="Mochy Shelf Panel" width="880" />

</div>

---

## Highlights

- **Hardware-Native Dynamic Island**: Sits inside the MacBook notch bezel or positions on notchless external monitors.
- **Glanceable Live Activities**: Real-time audio visualizers and album artwork, Pomodoro timers, download, AirDrop, and file transfer progress, battery charging wattage, and Caffeine wake-locks.
- **The Multi-Tool Shelf**: Drag files to the notch to park them. Convert image formats (JPEG, PNG, WebP, HEIC, TIFF, PDF), resize, or zip them with a single click, and hand them off directly to AirDrop.
- **Instant Clipboard History**: Persistent, searchable clipboard with slot quick-pasting from keys 1 to 9, automatic URL recognition, tracking parameter scrubbing, and tactile sound effects.
- **Modular Bento Dashboard**: Personalize your Home tab with drag-and-reorder cards: Now Playing, Today Calendar, Quick Controls, To-Dos, and Battery Hardware Vitals.
- **Idea Bin**: Rapid capture form for ideas, plain text input, image paste from clipboard. Add rating to ideas and save them for later.
- **Dock Glass Accessories**: Standalone floating frosted-glass chips anchored beside the macOS Dock with customizable depth, offset, translucency, and light reflections.
- **Trackpad Edge Controls**: Hold **Control (`⌃`)** and slide vertically along the extreme left or right edge of your Mac trackpad to smoothly adjust display **Brightness** and system **Volume** via Apple's native HUDs.
- **Gaze Tracking**: Optional on-device webcam tracking (off by default) with independent **Cursor Follow** and **Keyboard Focus Follow** toggles across side-by-side displays, including wireless displays like SideScreen.
- **100% Native**: Handcrafted in Swift, SwiftUI, AppKit, and Carbon HotKeys with zero web views, zero Electron bloat, instantaneous launch, and battery-friendly background idle states.
- **Ultra-Low Energy Impact**: Engineered to stay at most under 5 units in macOS Activity Monitor over a 12-hour power sprint.

---

## Tour of Mochy

### 1. The Dynamic Island & Live Activities

When idle, Mochy rests quietly inside the camera housing. The moment an event occurs, Mochy extends into dynamic ears flanking the camera:

| Live Activity | Behavior & Readout |
| :--- | :--- |
| **Now Playing** | Live album artwork on the left ear, dynamic animated equalizer bars with track accent colors on the right. |
| **Pomodoro & Timers** | Real-time circular progress ring on the left with countdown display; phase indicator (Focus, Short Break, Long Break) on the right. |
| **Download Monitor** | Active progress rings and transfer speeds for browser downloads, AirDrop transfers, and external drive copies. |
| **Charging** | Displays live battery percentage and charging state alongside real-time wattage draw. |
| **Caffeine** | Coffee cup indicator with countdown timer or indefinite wake-lock mode. |

> Hover over the notch (or trigger **⌃⌥Space**) to expand the island into a spacious multi-panel workstation. Swipe up on your trackpad to collapse, or press **⎋ Esc**.

<div align="center">
  <img src="docs/images/activity-media.png" alt="Now Playing Live Activity" width="760" />
  <br/>
  <img src="docs/images/activity-timer.png" alt="Timer Live Activity" width="760" />
  <br/>
  <img src="docs/images/activity-charging.png" alt="Charging Live Activity" width="760" />
</div>

---

### 2. Built-in Tabs & Panels

Mochy includes specialized tabs that can be enabled, disabled, and re-ordered in **Settings › Island Order**:

| Tab | Description |
| :--- | :--- |
| **Home** | Modular Bento dashboard showing your custom selection of up to 4 live cards: Now Playing, Today Agenda, Quick Controls, To-Do, Battery Vitals, and Weather. |
| **Now Playing** | Full media workstation with dynamic artwork-tinted backdrop, interactive playback scrubber, source app badge, and transport controls. Supports Music, Spotify, Podcasts, and browser sessions (YouTube, Twitter/X, and custom allowlists). |
| **Shelf** | Instant drop target for files. Park documents, drag them back out into any app, trigger batch AirDrop, or execute offline file conversions. Set automated clean-up timer. |
| **Clipboard** | Full-text searchable clipboard history. Press keys 1 to 9 to paste recent snippets back into the frontmost app immediately. Detects URLs for one-click browser opening and strips marketing tracking parameters. |
| **To-Do** | Daily scratchpad list. Detects URLs, strips https and www prefixes and UTM parameters. |
| **Idea Bin** | Two-field idea capture form with inline 5-star rating, plain text notes, and image paste support. New ideas append to the top of the stack with creation dates, and the island remains open while this tab is active. |
| **Pomodoro** | Configurable interval timer (Focus, Short Break, Long Break) with automatic cycle progression, independent countdown timers, and precision stopwatch. |
| **Calendar** | Full interactive monthly calendar with color-coordinated event dots and agenda view. |
| **System Vitals** | Real-time hardware telemetry: battery health percentage, cycle counts. |
| **Calculator** | Inline math expression solver. Press Return to automatically copy the result; maintains an interactive calculation history strip. |

---

### 3. Integrated File Tools

Inside the **Shelf** tab, click any file context menu or action button to process media completely offline without third-party converters:

- **Format Conversion**: Export images between **JPEG**, **PNG**, **WebP**, **HEIC**, **TIFF**, and **PDF**.
- **Resize & Compress**: Downscale images to 640px, 1024px, or custom dimensions; apply compression for email attachments.
- **Instant Zip Archiving**: Package one or multiple files into a `.zip` archive directly in the shelf.
- **Quick Look Integration**: Press Space or select Quick Look to preview parked files in full resolution.

---

## Dock Accessories

Mochy breaks beyond the notch with independent **Dock Accessories**, frosted-glass floating chips that anchor cleanly beside your macOS Dock.

<div align="center">
  <img src="docs/images/dock.png" alt="Dock Accessories" width="820" />
</div>

- **Companion Chips**: Keep quick access to **To-Do** and **Clipboard History** right next to your dock icons without cluttering your system dock.
- **Precision Positioning**: Customize horizontal offset and vertical depth to align cleanly with any monitor setup.
- **Glass & Material Tuning**: Adjust glass transparency, light sheen reflection, and icon scale to match the macOS desktop.
- **Quick Toggle**: Toggle all dock chips on or off anytime with the dock icon shortcut on the island header or in Settings.

---

## Trackpad Edge Controls

Adjust display brightness and system audio without reaching for function keys by sliding vertically along the outer edges of your MacBook trackpad or Magic Trackpad:

- **Control-Gated Activation**: Press and hold **Control (`⌃`)**, then drag up or down on either extreme side edge (configurable option to omit the modifier if desired).
- **Swappable Left / Right Mapping**: Defaults to **Left Edge → Brightness** and **Right Edge → Volume**, with paired toggles in Settings so changing one side automatically swaps the other.
- **Smooth HUD & Pointer Freeze**: Drives smooth proportional adjustments with Apple's native system HUD while freezing pointer drift during the drag and releasing immediately on lift or key release.
- **Live Edge Width Preview & Haptics**: Tune active edge zone width (`2%–16%`) with a live visual trackpad preview, adjust drag sensitivity (`0.5×–2.0×`), and toggle Force Touch vibrational detents.

---

## Gaze Tracking

Move your pointer or keyboard focus between side-by-side displays (including wireless Android displays via **SideScreen**) using your Mac's webcam and Apple's Vision framework — **100% on-device and off by default**:

- **Independent Toggles**: Turn **Cursor Follow Eye** and **Keyboard Focus Follow Eye** on or off separately to suit your workflow.
- **Quick Island Toggle**: A header button right next to **Now Playing** turns both modes off in one click (stopping the camera immediately) and restores your exact previous mode(s) when toggled back on.
- **Battery-Aware Pipeline**: Two-stage Vision tracking (head yaw every frame, pupil landmarks near the display boundary) at `6 / 10 / 15 fps` automatically pauses when only one display is connected, on sleep/screen lock, in Low Power Mode, or while the **Mirror** tab is open.
- **SideScreen-Safe Calibration & Guards**: 2-second per-display dot calibration saved by display role and UUID, configurable dwell delay, hysteresis, mouse idle guard, typing pause guard, and an option for whether the notch island follows the cursor across displays.

---

## Tactile Sound Design

Mochy incorporates an auditory feedback system that makes everyday interactions feel responsive and tactile. Choose custom sounds for clipboard copy events, to-do task additions, and completion:

`Pop` • `Click` • `Bubble` • `Chime` • `Glass` • `Bell` • `Note` • `Water Drop` • `Cash`

---

## Global Key Shortcuts

Mochy utilizes system-level Carbon hotkeys that work reliably regardless of the focused application. Rebind any shortcut in **Settings › Key Shortcuts**:

<div align="center">
  <img src="docs/images/settings-shortcuts.png" alt="Mochy Key Shortcuts Settings" width="760" />
</div>

---

## Settings Overview

Mochy provides a native preferences interface organized into clear sections:

<div align="center">
  <img src="docs/images/settings.png" alt="Mochy Preferences" width="760" />
</div>

- **General**: Launch at login, menu bar icon mode, multi-display pointer following.
- **Island**: Hover trigger delay, mouse exit delay, idle collapse timers, screen assignment (All, Built-in, Main, External), and screenshot visibility.
- **Appearance**: Translucency profiles, panel width and height dimensions, pill scale, ear padding, and custom cursor styling.
- **Live Activities**: Granular toggles for Now Playing, Pomodoro, Downloads, Charging, Caffeine, and Bluetooth Device Connection Notifications.
- **Trackpad**: Live edge-width preview (`2%–16%`), swapped left/right Brightness & Volume mapping, `Control` gating, cursor freeze, sensitivity, and haptic detents.
- **Gaze Tracking**: Independent Cursor Follow & Keyboard Focus Follow toggles, island-follows-cursor toggle, guided calibration, camera picker, anti-jitter guards, FPS & Low Power Mode pause, and Camera/Accessibility permission status.
- **Media Allowlist**: Control which website domains can project into the Dynamic Island (such as `youtube.com` or `x.com`).
- **Shelf Automation**: Ingest screenshots automatically, save downloads to shelf, and configure auto-clean retention windows.
- **Clipboard & Privacy**: Clipboard history limits, persistence across reboots, password manager exclusion, and automated tracking URL cleaner.

---

## Building from Source

### Prerequisites

- macOS 14.0 (Sonoma) or macOS 15.0+ (Sequoia)
- Apple Silicon Mac (`arm64`)
- Xcode Command Line Tools:
  ```bash
  xcode-select --install
  ```

### Build & Run

Clone the repository and run the automated build script:

```bash
# Clone the repository
git clone https://github.com/your-username/mochy.git
cd mochy

# Compile the native bridge, Swift binary, and assemble the app bundle
./build.sh

# Launch Mochy
open dist/Mochy.app
```

The `build.sh` script:
1. Compiles the high-performance Objective-C `MediaRemoteBridge` dylib using `clang`.
2. Compiles all Swift sources using `swiftc` with optimization flags (`-O`).
3. Assembles `dist/Mochy.app`, copies bundled audio resources, fonts, and property lists.
4. Ad-hoc codesigns the application bundle for immediate local execution.

> **Tip**: To enable **Launch at Login**, move `Mochy.app` into `/Applications`.

---

## Architecture & Privacy

- **100% On-Device & Private**: Mochy never connects to external servers. Your clipboard history, calendar events, to-dos, idea bin notes, and files remain strictly on your local machine.
- **Sensitive Clipboard Protection**: Automatically respects `org.nspasteboard.ConcealedType`, `com.agilebits.onepassword`, and transient pasteboard markers used by 1Password, Bitwarden, and Keychain.
- **Zero-Overhead Media Session Bridge**: Uses a sandboxed, low-privilege Objective-C bridge (`Native/MediaRemoteBridge.m`) communicating with system media daemons to deliver track metadata with virtually zero CPU utilization.

---

## Limitations

- **Hardware Controls**: CPU/GPU core temperatures, custom fan curves, charge limiting, and external DDC monitor brightness are outside of Mochy scope.
- **Media Remote Entitlements**: Under macOS 15+, web browser media requires allowlisting the specific domain in Mochy settings for Dynamic Island projection.

---

## License

Mochy is released under the [MIT License](LICENSE). Contributions, bug reports, and pull requests are welcome.

<div align="center">
  <sub>Crafted with precision for the Mac.</sub>
</div>
