# BikeBar

A tiny animated bicycle for the macOS menu bar. Single-file Swift app (`BikeBar.swift`), no dependencies.

- Left-click: ding the bell and pause/resume (paused state persists across launches)
- Right-click: Bicycle Style (Classic, Road, MTB, Aluminum, Front-Load Cargo, Long-Tail Cargo, Tarran T1 Pro, Univega Gran Turismo), Companions (front-load styles), Launch at Login, Quit
- Power-aware: pre-rendered Core Animation frames, pauses when hidden/asleep/locked or Reduce Motion is on, halves frame rate in Low Power Mode
- Single instance only

## Build

Requires Xcode Command Line Tools (`xcode-select --install`).

```sh
./build.sh
open BikeBar.app
```

Version 1.1 (2026-12-19): Reduce Motion support, single-instance guard, persisted paused state, richer VoiceOver label/value.
