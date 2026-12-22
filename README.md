# BikeBar

A tiny animated bicycle for the macOS menu bar. Single-file Swift app (`BikeBar.swift`), no dependencies.

<img width="304" height="165" alt="BikeBar Univega" src="https://github.com/user-attachments/assets/e1356004-fdcb-4f90-9025-940578eea3b8" />
<img width="304" height="152" alt="BikeBar Tarran" src="https://github.com/user-attachments/assets/28c14922-a9c4-4e59-b5e9-eb9f066125ce" />
<img width="304" height="163" alt="BikeBar classic" src="https://github.com/user-attachments/assets/96c91303-e48e-49ad-a62d-77a1eb72989c" />

- Left-click: ding the bell and pause/resume (paused state persists across launches)
- Right-click: Bicycle Style (Classic, Road, MTB, Long-Tail Cargo, Tarran T1 Pro, Univega Gran Turismo), Cargo & Companions (cargo styles), Pause/Resume, Mute Bell, Launch at Login, Quit
Various Bicycle Types:
<img width="720" alt="bikebar-showcase-light" src="https://github.com/user-attachments/assets/8a6ce21f-b6b1-4f5c-9d0b-89c29b0fa62e#gh-light-mode-only" />
<img width="720" alt="bikebar-showcase-dark" src="https://github.com/user-attachments/assets/d3a97068-1306-4050-8fd5-042fa1679fd0#gh-dark-mode-only" />


- Power-aware: pre-rendered Core Animation frames, pauses when hidden/asleep/locked or Reduce Motion is on, halves frame rate in Low Power Mode
- Single instance only

## Install

Requires Xcode Command Line Tools (`xcode-select --install`). One line:

```sh
git clone https://github.com/Byfield97/Mac-Bike-Bar.git && cd Mac-Bike-Bar && chmod +x build.sh && ./build.sh && open BikeBar.app
```

## Build

From a checkout of this repo:

```sh
./build.sh
open BikeBar.app
```

Version 1.1 (2026-12-19): Reduce Motion support, single-instance guard, persisted paused state, richer VoiceOver label/value.
