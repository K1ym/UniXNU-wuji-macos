# NativeMetal Porting Blueprint: Adreno 840v2 (`0x44050A01`, SM8850)

Goal: run **native `NativeMetal`** (`objc/NativeAdrenoMetalV2 -> cpp/air-to-nir -> rust/metal-plan -> cpp/pm4-a740 -> rust/backend-xnu-adreno`) directly on Wuji's **Adreno 840v2** with zero `metal2vulkan`/Turnip overhead.

## Why Wuji Has a Huge Head Start
- Wuji's `scripts/adreno840/` kernel driver **already implements `NativeAdreno` ABI v2** (Methods `1..16`, `NativeAdrenoParamsHostImport=1`, `NativeAdrenoParamsOwnedCoherent=2`, exact struct sizes matching `NativeMetal/rust/backend-xnu-adreno/src/abi.rs`).
- We do **NOT** need PR #93/#97's `Sm8750Gpu` (`0x4133` `a830-direct`) transport layer — we talk directly to mainline `backend-xnu-adreno`!
- `NativeAdrenoSmmuTablePool` carves 4 KiB SMMU table slices from a contiguous buffer using 4096-byte span increments, so it is natively compatible with **Hybrid 16 KiB CPU + 4 KiB GPU** pages.
- `NativeAdrenoRing.{h,cpp}` now disables IFPC **before** context reset/flush/WFI (ported from `UniXNU/Adreno740` `7bc4d61`).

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

## Phased Bring-Up Plan
1. **Base**: `UniXNU/NativeMetal` `main` + PR #93 (split #98/#99) chip-templated A8XX emitter + `snwct/NativeMetal_SM8750` `b3b2d7a` (`chip_id` from `fn->_device`).
2. **Phase 3A (First Pixels)**: Add `0x44050A01`, 18 MiB `kA840*` GMEM carve-outs, `a8xx_gen2` ir3 flags, `pitch * 8`, `dsb sy`. Verify `pm4_a740_test` + `cffdump` zero warnings + `cargo test --workspace` + on-device `nm-gpubench --bundle` 7/7 pixel checks.
3. **Phase 3B (Desktop & 120 Hz)**: Cherry-pick PR #97 macOS 27.3 optimizations (SYSMEM FBF for `>= 2MP` linear `WindowServer` Liquid Glass passes, `MTLGPUFamilyApple1/2/3` + `BGR10_XR`, ObjC stack zero-init removal & async commit, cross-process recovery quarantine fix).
4. **Phase 3C (Full Throughput)**: Enable UBWC 6.0 + add `NativeAdreno` ABI v2 Methods 19/21 (`SubmitManifestFlex`), `STAT` shared status page, and `IMPORT_RW_COHERENT` to `scripts/adreno840/`.
