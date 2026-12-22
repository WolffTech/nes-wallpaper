<!-- SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech> -->
<!-- SPDX-License-Identifier: GPL-2.0-only -->

# Vendored code

Swift Package Manager dependencies (currently only the Sparkle update
framework) are not vendored here; they are pinned to exact versions in
`Package.resolved`.

## FCEUX core

- Upstream: https://github.com/TASEmulators/fceux
- Release: [v2.8.1](https://github.com/TASEmulators/fceux/releases/tag/v2.8.1)
- Pinned commit: `96a1db9b98e553a8514a1d63c1bcf8ae8bb7c1e8` (vendored 2026-12-12)
- License: GNU General Public License version 2 or later for the FCEUX core;
  incorporated components retain the compatible licenses documented in
  `THIRD_PARTY_NOTICES.md`.
- Vendored copy: `Sources/CFCEUX/fceux/` — a subset of upstream `src/`:
  - Root files including `boardctl.cpp` and `boardctl.h`, except `CMakeLists.txt`,
    `auxlib.lua`, `fceulua.h` and `lua-engine.cpp`.
  - `boards/`, `input/`, `palettes/`, `fir/` and `utils/` except `utils/ConvertUTF.c`.
    Its licensed header remains for a Windows-only path in `xstring.cpp`.
  - From `drivers/common/`, only the video filters (vidblit, hq2x/hq3x,
    scale2x/3x/scalebit, nes_ntsc) and `os_utils.cpp` and `os_utils.h` for
    the core's file existence checks.
  - Omit the frontends, `lua/` and `rcheevos/`. SwiftPM excludes `fir/` and
    `palettes/conv.cpp` from compilation.

### Local modifications

- 2026-08-11: Added `Sources/CFCEUX/fceux/drivers/sdl/sdl.h`, a stub that
  includes `driver.h` and declares the frontend globals the core
  references (`dendy`, `pal_emulation`, `swapDuty`), which are defined in
  `Sources/CFCEUX/shim/fceux_shim.cpp`.
- 2026-08-11: `Sources/CFCEUX/fceux/x6502.cpp` removes debugger/test counters from the CPU
  loop, keeping unused per-instruction bookkeeping out of the embedded core.
- 2026-12-12: Upstream removed the SDL header fallback. SwiftPM now compiles
  `fceu.cpp` through `Sources/CFCEUX/shim/fceux_core.cpp`, which includes the
  stub first. The package excludes the standalone translation unit to avoid
  duplicate definitions.
- 2026-12-22: `video.h`, `video.cpp`, `fceu.cpp`, `state.cpp`, and
  `palette.cpp` track whether the current frame has GUI overlays so
  `FCEU_PutImage` skips the 64 KB `XBuf -> XBackBuf` copy when no overlay is
  active while preserving savestate and pause semantics.
- 2026-12-22: `drivers/common/vidblit.cpp` replaces per-pixel
  `_ModernDeemphColorMap<1>` on unscaled 16/32-bit blits with `deemphTranslate`
  table lookups, skips `FilterGamePixel` and `DrawFilteredGui` passes when no
  GUI overlay is active, and supports half-height (`yscale == 1`) NTSC output
  without row doubling. `drivers/common/nes_ntsc.h` uses 32-bit `uint32_t` for
  `nes_ntsc_rgb_t` to halve the NTSC lookup table size on 64-bit platforms.

The shim (`Sources/CFCEUX/shim/`) implements the `FCEUD_*` driver interface headlessly
and exposes the C API in `Sources/CFCEUX/include/fceux_c.h`.

For updates, verify the release tag and copy the subset above from the pinned
commit, preserving the stub and CPU changes. Compare the result against upstream,
update both pins here and in `THIRD_PARTY_NOTICES.md`, then run `swift build`,
`swift test` and `Scripts/smoke-test.sh`. The local `vendor/fceux-upstream`
clone is outside the vendored source and is not committed.
