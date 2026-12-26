# BikeBar

A tiny animated bicycle for the macOS menu bar. Single-file Swift app (`BikeBar.swift`), zero third-party dependencies, built directly with AppKit.

<img width="304" height="165" alt="BikeBar Univega" src="https://github.com/user-attachments/assets/e1356004-fdcb-4f90-9025-940578eea3b8" />
<img width="304" height="152" alt="BikeBar Tarran" src="https://github.com/user-attachments/assets/28c14922-a9c4-4e59-b5e9-eb9f066125ce" />
<img width="304" height="163" alt="BikeBar classic" src="https://github.com/user-attachments/assets/96c91303-e48e-49ad-a62d-77a1eb72989c" />

## Features

- **Left-click**: Ding the style-specific synthesized bell and pause/resume the ride (paused state persists across launches; when Reduce Motion is enabled, left-click rings the bell only).
- **Right-click (or Control-click)**:
  - **Bicycle Style**: Classic, Road Bike, MTB, Long-Tail Cargo, Tarran T1 Pro, Univega Gran Turismo
  - **Cargo & Companions** *(Long-Tail Cargo & Tarran T1 Pro)*: None, Dog, Cat, Dog & Cat, Kid, Groceries, Cargo Boxes
  - **Pause / Resume**: Pause or resume silently without ringing the bell
  - **Mute Bell**: Silence left-click bell chimes (persisted across launches)
  - **Launch at Login**: Native `SMAppService` integration (macOS 13+)
  - **Quit BikeBar** (`⌘Q`)
- **Style-specific details**:
  - **Tarran T1 Pro**: Auto-deploys its Dynamic Dualdrive landing gear when paused.
  - **Univega Gran Turismo**: Hammered fenders, compact Wald basket on a Jack rack, and a safety flag fluttering in the breeze.
  - **Long-Tail Cargo**: Xtracycle-style 26"/20" mullet wheel setup with a faster-spinning rear 20" wheel, rear fender, running board, and Hooptie kid rail.
  - **Synthesized bells**: Every bicycle style synthesizes its own bell timbre in memory as a 16-bit WAV on first click—from bright brass and titanium double-tings to an oversized cruiser ding-dong and e-bike chime—with zero bundled audio files.
- **Native rendering, power-aware & accessible**:
  - Pre-renders a 40-frame loop lazily as monochrome template `NSImage`s (`isTemplate = true`) rendered directly by `NSStatusBarButton`, matching native menu bar brightness/vibrancy and automatically fading on inactive monitors in multi-display setups.
  - Swaps pre-rendered frames on a coalesced timer (20 FPS normal, 10 FPS in Low Power Mode) and stops completely (0 wakeups/sec) when paused, hidden in fullscreen, screen locked, display/system asleep, or another user session is active.
  - Respects macOS **Reduce Motion**, exposes dynamic **VoiceOver** labels/values (style, companion, and animation state), and enforces a **single running instance**.

## Bicycle Styles & Cargo

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="Media/bikebar-showcase-dark.png" />
  <source media="(prefers-color-scheme: light)" srcset="Media/bikebar-showcase-light.png" />
  <img width="720" alt="BikeBar bicycle styles and cargo companions" src="Media/bikebar-showcase-light.png" />
</picture>

## Install

Requires macOS 11+ and Xcode Command Line Tools (`xcode-select --install`). One line:

```sh
git clone https://github.com/Byfield97/Mac-Bike-Bar.git && cd Mac-Bike-Bar && chmod +x build.sh && ./build.sh && open BikeBar.app
```

## Build

From a checkout of this repo:

```sh
./build.sh
open BikeBar.app
```

To regenerate `AppIcon.icns` from a custom square PNG (ideally 1024×1024) and rebuild:

```sh
./make-icon.sh path/to/icon.png
```

## Changelog

- **Version 1.2.1 (2026-12-25)**: Switched to native template `NSImage` rendering on `NSStatusBarButton` so icon brightness matches system menu bar icons and automatically fades on inactive monitors in multi-display setups.
- **Version 1.2 (2026-12-21)**: Xtracycle-style Long-Tail Cargo redesign; expanded Cargo & Companions (Dog, Cat, Dog & Cat, Kid with Hooptie rail, Groceries, Cargo Boxes) across both Long-Tail Cargo and Tarran T1 Pro; removed Aluminum and generic Front-Load Cargo styles; right-click Pause/Resume and Mute Bell controls; Univega fender/basket and Tarran landing gear geometry refinements; single-pass launch rasterization, seamless phase across appearance/scale changes, Auto Layout centering, and cleaner Reduce Motion handling.
- **Version 1.1 (2026-12-19)**: Reduce Motion support, single-instance guard, persisted paused state, richer VoiceOver label/value.
