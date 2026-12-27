# MHW-AILearn

English | [简体中文](README.md)

A **monster behavior learning and move-acting** mod (v6.6.7) for *Monster Hunter: World*.

MHW-AILearn loads into the game process as a Stracker's Loader-compatible plugin (DLL) with an embedded Lua runtime. It continuously observes monster behavior and damage data during combat, learns single moves and combos that are effective against the player, and then **acts out monster moves** in later fights so that monsters gradually adapt to the player's playstyle.

> ⚠️ This mod modifies in-game monster behavior. Please follow the relevant game/platform rules and evaluate and accept the risks of use yourself.

## Features

- **Two learning modes**
  - Combo learning: segments player-damage episodes by time and damage, builds candidate combos, scores them by damage, hit rate and kills (with Bayesian shrinkage), and freezes the top-N as a policy.
  - Single-move learning (default): learns A→B move transitions with bandits (UCB1 / epsilon-greedy / greedy), with distance-split pools, flying/transition action pools, four-direction hit records, and party-wide damage tracking.
- **Move acting**: after safety guards pass (in quest, both sides alive, within range, etc.), the learned policy takes over monster actions with cooldowns, rate limits and retry caps.
- **Single-move hit gate**: single-move A→B proxy requires A to hit first (direct damage reaching the threshold, or a player/party hurt-action change during A — a dodge via invincibility frames with zero damage still counts as a hit); after a hit, A→B can be proxied without re-checking for 21 seconds (`micro_hit_detect_cooldown=21.0`); if A missed and the window expired, B is not chained to avoid whiffing.
- **Phased difficulty profiles**: as monster HP drops, the profile switches among `benevolent` / `wounded` / `low_hp` / `critical`, dynamically adjusting move selection and exploration.
- **Dangerous-action isolation**: `RiskActionPool` / `ForbiddenFSM` / `ForbiddenTHK` filter out moves and states that could soft-lock a monster, enter invincibility frames, or leave combat.
- **Lightweight persistence**: in-memory only by default; when `persist_to_disk` is explicitly enabled, data is stored per monster ID as versioned Lua files with backup rotation.
- **In-game log panel**: a D3D11 hook overlay with no external UI library, with Chinese/English switching.
- **Auto proxy learning**: `F5` toggles one-key auto learning & proxy (**on by default**). Town/non-town are handled uniformly on **map change** using the four `town_maps` whitelist maps:
  - Changing to a town map: config hot-reload (keeping the F5 toggle state), learning disabled and memory cleared always run; when F5 is on and learning was still enabled before returning to town (unsaved data), it auto-saves (`flushAll` + `saveAll`) **before** clearing; when F5 is off it does not auto-save.
  - Changing to a non-town map: memory is kept; when F5 is on, learning auto-starts and Del is auto-run after 2 seconds to enter move acting, **only if the current monsters already have learning data** (otherwise stays in learning mode; no proxy without learned data); when F5 is off no auto learning/proxy.
  - Prints "One-key auto learning & proxy: ON/OFF".

## Modes and Hotkeys

The mode is set by `Config.mode`:

| Mode | Description |
| --- | --- |
| `learning` | Native learning (default): records and learns only, no move acting |
| `fixed` | Move acting: takes over monster actions using the frozen policy / single-move pool; also used for iterative move selection |
| `off` | Fully disabled |

| Hotkey | Function |
| --- | --- |
| `Insert` | Start / pause learning |
| `Delete` | In learning mode: settle and enter move acting; in acting mode: iterate moves / update checkpoint, learning enabled simultaneously |
| `Home` | Exit acting and learning at the same time → back to native learning |
| `F5` | One-key auto learning & proxy (on / off) |
| `F6` | Show / hide the log panel |
| `F7` | Switch panel/log between Chinese and English |
| `F12` | Toggle combo mode / single-move mode |

## Installation

1. Install and configure [Stracker's Loader](https://www.nexusmods.com/monsterhunterworld/mods/1982) (the MHW mod loader).
2. Copy and merge `build/deploy/nativePC` from this repository into the game root (usually `.../Monster Hunter World/`, so that `nativePC/plugins/MHW-AILearn.dll` takes effect).
3. Launch the game. The DLL initializes after about 2 seconds, loading the log panel and starting the Lua runtime.

Main files under `nativePC/plugins/`:

| File | Description |
| --- | --- |
| `MHW-AILearn.dll` | The mod itself (C++ runtime + embedded Lua scripts) |
| `MHW-AILearn.panel.jpg` | Log panel background image (optional; falls back to a solid color when missing) |
| `MHW-AILearn.exp` / `MHW-AILearn.lib` | DLL link artifacts, only needed when building; no need to distribute |

Optional control files in the same directory:

- `MHW-AILearn.no-overlay`: disable the log panel when present
- `MHW-AILearn.no-draw`: do not draw the panel when present (logic keeps running)

Runtime logs are written to `MHW-AILearn.log` next to the DLL.

## Configuration

All tunable parameters live in [`scripts/ai/config.lua`](scripts/ai/config.lua): sampling frequency, combo segmentation thresholds, scoring weights, bandit parameters, single-move interception probability, phase profiles, safety guards, data directory and logging. Changes hot-reload when switching to the four town maps (`F5` is the one-key automation toggle, on by default).

Note: runtime scripts are **embedded in the DLL**. After editing anything under `scripts/`, you must regenerate the embedded source and rebuild the DLL for the change to take effect (see "Building from Source" below).

## Data and Persistence

- The data directory is set by `Config.data_dir`, default `MHW-AILearn/data` (relative to the game working directory).
- Layout: `index.lua` (index) and `monsters/<monster_id>.lua` (one versioned data file per monster), written via temp-file replacement with `*.bakN.lua` backups.
- Writing to disk is controlled by `Config.persist_to_disk`. It defaults to `true` in `config.lua` while the code itself defaults to disabled (memory only). Set it to `false` to strictly forbid disk writes.

## Building from Source

Requirements:

- Windows x64, MSVC (Visual Studio C++ toolchain)
- Bundled sources: Lua (`deps/engine/lua`), LuaFileSystem, SafetyHook / Zydis (`deps/safetyhook`)
- Legacy engine interface headers (`engine/src`)

Steps:

1. **Generate embedded scripts** (packs `scripts/` into `build/generated_embedded_scripts.cpp`; `scripts/ai/sim/` test scripts are excluded):

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File tools\gen_embedded_scripts.ps1
   ```

2. **Build `MHW-AILearn.dll`**: with MSVC x64, compile and link the runtime and UI sources under `src/`, the bundled Lua and SafetyHook/Zydis sources under `deps/`, and the generated `build/generated_embedded_scripts.cpp` into a DLL placed under `nativePC/plugins/`.

   > The repository does not currently ship a build script/project for the main DLL; `build/deploy/nativePC/plugins/MHW-AILearn.dll` is a prebuilt artifact. Bring your own MSVC project (or command-line build script) and make sure the exported functions (`Load`, `MHW_AILearn_*`) and build macros match the existing artifact.

3. **Lua syntax check** (optional): `build/make_luacheck.bat` calls Visual Studio's `vcvars64.bat` to build `build/lua_check.exe` (a Lua interpreter), after which `build/check_all_lua.lua` can validate script syntax in batch. Note that the VS path in the script is hardcoded and needs adjusting for your machine.

## Repository Layout

```
MHW-AILearn/
├─ src/                 C++ runtime sources
│  ├─ dllmain.cpp       Export entry points, bootstrap thread
│  ├─ mhwai_runtime.cpp Embedded Lua runtime, game hooks, script loading
│  ├─ core/             Diagnostic log, memory, language, embedded-script interfaces
│  └─ ui/               D3D11 log panel and log cache
├─ engine/src/          Legacy engine interface headers (lua_fast.h, game_utils.h)
├─ deps/                Third-party sources (Lua, lfs, SafetyHook, Zydis, etc.)
├─ scripts/             Lua scripts (packed into the DLL)
│  ├─ ai_main.lua       Lua entry point (on_init / on_time)
│  ├─ ai/               Learning, scoring, policy, execution, storage modules
│  │  └─ sim/           Offline self-test cases (not embedded in the DLL)
│  └─ data/             In-script data and manifests
├─ tools/               Build helper scripts (gen_embedded_scripts.ps1)
└─ build/               Generated files, check tools, and deployment artifacts
```

## Development and Self-Test

- The responsibility of each Lua module is described in the header comments of `scripts/ai/*.lua` (e.g. `core` utilities, `store` persistence, `miner` combo segmentation, `scoring`, `policy`, `learner`, `executor`, `micro_pool`/`micro_executor` single-move learning and execution).
- The offline self-test entry point is `scripts/ai/sim/run.lua` (no game required; the storage round-trip case needs `lfs` and a system temp directory). Run it with Lua's module search path pointing at the `scripts/` directory, e.g. using `build/lua_check.exe`.

## License

This project is licensed under the [GNU General Public License v3.0](LICENSE). See the [LICENSE](LICENSE) file in the repository root.

The project is intended for learning and research purposes only; do not use it in online scenarios that undermine fair play.
