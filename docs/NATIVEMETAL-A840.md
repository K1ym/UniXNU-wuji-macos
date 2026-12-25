# Native GPU Blueprint: Adreno 840v2 (`0x44050A01`, SM8850)

Primary goal: **native `NativeMetal`** (`AIR -> NIR -> IR3 -> PM4`, zero `metal2vulkan`) on Wuji's **Adreno 840v2** over Wuji's existing `NativeAdreno` ABI v2 kernel driver (`13IOAccelerator`).

Secondary evaluated reference/fallback: **`yzddmr6/onepluspad-2pro-macos` v0.15.0 `TurnipMetal`** (BSD-2-Clause-Patent, 12,451 LoC, direct LLVM AIR->NIR->ir3->Mesa Turnip without `metal2vulkan`, MotionMark 1.3.1 = **3,471** on A830, 115 FPS scroll, 24 us submit-wait).

## Exact Silicon Differences: A830 (`a8xx_gen1`) vs Wuji A840v2 (`a8xx_gen2`)

| Parameter | Adreno 830 (`0x44050001`) | **Wuji Adreno 840v2 (`0x44050A01`)** |
|---|---|---|
| Chip ID whitelist | `0x44050001` | `0x44050A01` (update `pm4`, `air-to-nir`, `ffi`, `objc`) |
| GMEM size | 12 MiB (`0x00C00000`), 6 CCU | **18 MiB (`0x01200000`)** — add `kA840SysmemCache` / `kA840GmemCache` in `chip_gmem.hpp` |
| UBWC | Mode 5 (`UBWC 5.0`) | **Mode 6 (`UBWC 6.0`, `HBB = 16`, `MAL = 32`)** — start Linear/Tiled, then enable UBWC 6.0 |
| `QCTDD10982019_double_pvtmem_size` | `true` | **`false`** (verified on A840v2 iPadOS 27 `patches/mesa/wuji-04`) |
| `has_fs_tex_prefetch` | `true` | **`false`** |
| `has_salu_int_narrowing_quirk` | `true` | `true` |
| Preamble `load_global` | — | Enable (verified in `wuji-03`) |
| `A8XX_TEX_MEMOBJ_6_TEX_LINE_OFFSET` | pitch | **bits (`pitch * 8`)** (verified in `wuji-02`) |
| WC CB submission barrier | — | `dsb sy` before submit (verified in `wuji-01`) |

## Workspace & Bring-Up Phases
- Local workspace: `/home/lev/unixnu-work/NativeMetal-wuji` (`UniXNU/NativeMetal` `main` + remotes for `BapiGso/NativeMetal` `feat/a830` PR #93 and `snwct/NativeMetal_SM8750`).
- **Phase 3A**: Add `0x44050A01`, 18 MiB `kA840*` GMEM carve-outs, `a8xx_gen2` ir3 flags, `pitch * 8`, `dsb sy`. Verify `pm4_a740_test` + `cffdump` + `cargo test --workspace` + on-device `nm-gpubench --bundle` 7/7 pixel checks.
- **Phase 3B**: Cherry-pick PR #97 macOS 27.3 optimizations (SYSMEM FBF for `>= 2MP` linear `WindowServer` Liquid Glass passes, `MTLGPUFamilyApple1/2/3` + `BGR10_XR`, ObjC stack zero-init removal & async commit, recovery quarantine fix).
- **Phase 3C**: Enable UBWC 6.0 + add `NativeAdreno` ABI v2 Methods 19/21 (`SubmitManifestFlex`), `STAT` shared status page, and `IMPORT_RW_COHERENT` to `scripts/adreno840/`.
