# Minecraft on macOS

> Run Minecraft Bedrock natively on Apple Silicon.
> No virtual machine, no Google Play, no launcher login screen.

**中文版**: [简体中文](README.zh.md) · **English**: this file

![Platform](https://img.shields.io/badge/platform-macOS%20arm64-lightgrey)
![Status](https://img.shields.io/badge/status-experimental-orange)
![License](https://img.shields.io/badge/license-GPL--3.0-blue)

This repository contains the build system and the patches needed to run Minecraft Bedrock
(1.19.70 – 1.26.x) natively on Apple Silicon, on top of
[mcpelauncher](https://github.com/minecraft-linux/mcpelauncher-manifest).

It does **not** contain any Minecraft game files. See [Downloads](#downloads).

---

## What this is

Minecraft Bedrock ships as a native ARM64 binary on Android (`libminecraftpe.so`).
macOS has no official Bedrock client, but both platforms are ARM64 with an ELF-style
loading model, so the Android binary can be loaded directly on macOS behind a thin
compatibility layer — no emulation, no virtual machine.

```
Minecraft 1.26.66 (APK)
  ├─ lib/arm64-v8a/libminecraftpe.so     native ARM64 code
  └─ assets/
        │
        ▼  mcpelauncher linker (bionic → macOS)
    libc-shim + host symbol forwarding
        │
        ▼  ANGLE (libEGL / libGLESv2), built with angle_enable_metal
    OpenGL ES 3.0
        │
        ▼
    Cocoa window backend (this repo)
    NSWindow + NSView + CAMetalLayer
```

## Why this instead of the alternatives

| | This project | Virtual machine | PlayCover | mcpelauncher-swift |
|---|---|---|---|---|
| Native ARM64 execution | ✅ | ❌ emulated/nested | ✅ | ✅ |
| Needs Google Play purchase | ❌ | — | ❌ | ✅ required |
| Works from a local APK | ✅ | — | ❌ needs IPA | ❌ |
| Window backend for macOS | ✅ Cocoa + CAMetalLayer | — | UIKit bridge | ✅ |
| Source available | ✅ | — | ✅ | ✅ |

## Status

| Component | State |
|---|---|
| ARM64 client build | works |
| Cocoa window backend (this repo) | works |
| ANGLE built from source with Metal | works |
| Game engine boot (1.26.66) | works — reaches the Microsoft signaling service |
| Metal backend + FBO compositor presentation | works (image on screen) |
| Dynamic window resize | works |
| Gamepad / audio | pending |

Rendering is the current blocker: the OpenGL/CGL backend renders off-screen, and the
Metal backend crashes on multi-threaded context use. Details in
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Downloads

Prebuilt apps are published at **https://mc.silentstudio.cn/mac**.

This repository only carries source, patches and build scripts.

## Build from source

```bash

On Linux (aarch64), scripts/build-client.sh auto-detects the platform and runs scripts/build-linux.sh (needs clang, GTK3, WebKit2GTK 4.1 and libayatana-appindicator3-dev).
brew install cmake ninja python3
./scripts/build-client.sh              # fetch + patch + compile
./scripts/build-app.sh /path/to/game   # produce .app
./scripts/make-dmg.sh "Minecraft 1.26.66.app"
```

Getting an APK and extracting the game data:

```bash
./scripts/fetch-apk.sh                 # prints instructions
```

Full notes — including how to build ANGLE without CIPD access — are in
[docs/BUILD.md](docs/BUILD.md).

## Repository layout

```
cocoa-backend/     macOS window backend (MIT), reusable in other projects
patches/           patches against mcpelauncher (GPL-3.0)
scripts/           build / package scripts
docs/              architecture and build notes
```

## Legal

- Minecraft is a trademark of Mojang Synergies AB. No game assets are distributed here.
- `patches/` is GPL-3.0, inherited from mcpelauncher.
- `cocoa-backend/` is MIT.
- ANGLE is BSD-3-Clause.

See [LICENSE-NOTES.md](LICENSE-NOTES.md).
