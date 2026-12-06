# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

Zigboy is a Game Boy / Game Boy Color emulator in Zig. The project is written in **French**: code comments, doc comments, build step descriptions, commit messages, README and the `zigboy.ini` keys. Keep new comments and docs in French.

## Toolchain

Zig **0.17.1**, pinned in `minimum_zig_version` of [build.zig.zon](build.zig.zon); CI (`mlugg/setup-zig`) reads the same field. The only dependency is the `sdl` package (castholm/SDL, SDL3 built from C sources).

## Commands

```sh
zig build                        # build zig-out/bin/
zig build run -- <rom.gb|.gbc>   # run the emulator
zig build test                   # everything: core unit tests, frontend tests, Blargg, acid2, mooneye, Tetris, Pokémon Red, Pokémon Crystal
zig build test -Drequire-test-roms   # as CI does: a missing test ROM fails instead of being skipped
zig fmt --check build.zig src tests  # CI checks formatting
```

Narrower steps (each also part of `zig build test`, except `sst` and `doctor`; CI runs `sst` as a separate step):

- `zig build blargg` — Blargg ROMs: cpu_instrs, instr_timing, dmg_sound, cgb_sound, oam_bug (forced to DMG: their header says CGB-compatible, and the CGB has no OAM bug)
- `zig build acid2` — dmg-acid2 and cgb-acid2, pixel-exact against reference PNGs
- `zig build mooneye` — mooneye ROMs: emulator-only MBC, acceptance/timer, ppu/stat_lyc_onoff
- `zig build tetris` / `zig build pokemon` / `zig build crystal` — scripted playthroughs of commercial ROMs in `roms/` (always skipped if absent, even with `-Drequire-test-roms`); `crystal` runs in CGB mode and hashes `color_framebuffer`
- `zig build sst [-- 27 cb37]` — SingleStepTests for the CPU, optionally only some opcodes (hex). STOP (`10`) and HALT (`76`) are skipped unless named explicitly.
- `zig build doctor -- <rom> <log>` — writes a Gameboy Doctor trace (then compare with `python test-roms/gameboy-doctor/gameboy-doctor <log> cpu_instrs <n>`).

Test ROMs live in `test-roms/` (git-ignored); the download commands are in the README and in [.github/workflows/ci.yml](.github/workflows/ci.yml). ROM-based harnesses run in ReleaseSafe (overflow checks stay on) with `has_side_effects = true` so results are never served from cache.

## Architecture

- **`src/gb/` — the core, module `gb`** (root: [src/gb/gameboy.zig](src/gb/gameboy.zig)). Depends only on `std`: no SDL, no filesystem, no `imports` in its `addModule`. It must stay headless-testable (and WebAssembly-compilable). The frontend imports `gb`, never the reverse. Disk I/O (`.sav`, `.state`) is done by the frontend, which hands bytes to the core.
- `GameBoy` = `Cpu` + `Bus`. The `Bus` owns memory and every peripheral (cartridge/MBC, timer, PPU, APU, joypad, serial, IF/IE, DMA/HDMA, CGB banks). `GameBoy.step` runs one CPU instruction then `bus.tick(m_cycles)` advances peripherals; HDMA stalls the CPU via `bus.dma_stall`. The `GameBoy` is large: allocate it on the heap.
- Peripherals only advance after a whole instruction. When an effect depends on the M-cycle *inside* the instruction (DMG OAM corruption bug), the CPU counts it in `cpu.mc` (advanced by `read`/`write`/`access`/`idle` and internal cycles) and the bus projects the PPU forward by `4 × mc` dots (`Bus.oamBug` → `Ppu.oamBug`). CPU memory accesses must go through those helpers, not `bus.read`/`bus.write` directly.
- The model (DMG vs CGB) is chosen from cartridge byte 0x0143 (`Model.detect`) and passed to `GameBoy.initModel`; CGB-only behavior is gated on `bus.model` / `ppu.cgb`.
- **Save states**: [src/gb/state.zig](src/gb/state.zig) serializes structs generically via `@typeInfo`, field by field in declaration order (pointers/slices must be listed in `skip`). **Adding, removing or reordering a serialized field changes the format: bump `state.version`** and keep loading of older versions in `GameBoy.loadState` (currently loads v3–v7; v3 only in DMG mode). Loading is all-or-nothing (decoded into a copy).
- **`src/frontend/`** — SDL3 frontend (the only code importing `sdl`/`c`). [main.zig](src/frontend/main.zig) runs the frame loop (run until `frame_ready`, convert framebuffer through `palette.zig`, pace at 59.73 Hz with `pacing.zig`, push APU samples with `audio.zig`). `config.zig` reads/rewrites `zigboy.ini` in the working directory; `menu.zig` is the in-window menu bar; `save.zig` handles `<rom>.sav` (incl. MBC3 RTC with host time) and `<rom>.state`.
- Frontend tests go through [src/frontend/tests.zig](src/frontend/tests.zig), which imports only the SDL-free files, so `zig build test` never compiles SDL (CI has no display). A new SDL-free frontend file with tests must be added there.
- **`tests/`** — harnesses outside the core. [tests/script.zig](tests/script.zig) is the shared autopilot for game tests (model from the header via `Model.detect`; CGB games hash `color_framebuffer`): a joypad script (`wait`, `tap`, `hold`, `rel`, `check NAME HASH`) replayed deterministically, with screen checkpoints stored as Wyhash hashes (no commercial images in the repo). On mismatch it writes `<name>-<point>.ppm`; if the change is intended, inspect the image and update the hash in the script.

## Conventions

- No commercial ROMs, `.sav` or `.state` files are committed (`roms/` and these extensions are git-ignored).
