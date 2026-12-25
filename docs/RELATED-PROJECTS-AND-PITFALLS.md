# Related Projects, Full-12G RAM Design & Pitfalls Avoided

Researched 2026-12-25 across the active UniXNU macOS 27.3 (`26C5035r`) and Snapdragon 8 Elite / Gen 5 ecosystem.

## Reference Projects Surveyed

| Project | SoC / GPU | Key Takeaways for Wuji SM8850 |
|---|---|---|
| [`UniXNU/UniXNU`](https://github.com/UniXNU/UniXNU) (`4a9aab7`) | Framework | macOS 27.3 `26C5035r` 77-patch OS stack, `#435` promoted 8 generic arm64e patches, Spotlight-off default, SIP-safe SecureToken disable, `smbfs`, `FairPlayIOKit`, `GopFramebuffer` ABI v2 + `CursorPlane`. |
| [`UniXNU/UniXNU-sheng`](https://github.com/UniXNU/UniXNU-sheng) (`5f4c6cc`) | SM8550 / A740 | Primary daily macOS 27.3 reference: Hybrid 16K/4K, `aks-keybag=1`, `aks-data-identity=1`, `dpu-vblank=1`, 4 verified `26C5035r` `text_fixups`, public `26C5035r` ABI fixture JSONs. |
| [`GuangYiDing/OPPO-Pad-Mini-macOS-Release`](https://github.com/GuangYiDing/OPPO-Pad-Mini-macOS-Release) | **SM8845P / A829** | Closest sibling SoC (Snapdragon 8 Gen 5, 8.8" tablet) running native macOS 27.3! Uses `owned_memory_size = "0x180000000"` + `owned_memory_excluded_ranges` + `owned_memory_outside_ranges = 64` + `reclaim-bs=1` + explicit `owned_memory_outside_reserved` + GPU/HTW/CPUSS LLCC tuning. |
| [`yzddmr6/onepluspad-2pro-macos`](https://github.com/yzddmr6/onepluspad-2pro-macos) (`v0.15.0`) | SM8750 / A830 | Proven Gen8 macOS 27.3 bring-up, charging pump/cell-temp thermal design, TurnipMetal comparison benchmarks. |
| [`UniXNU/NativeMetal`](https://github.com/UniXNU/NativeMetal) (PR #93, #97, #98, #99) | A740/A750 → A830 | Zero-`metal2vulkan` native `AIR -> NIR -> IR3 -> PM4`. PR #93 (split into #98/#99) provides clean chip-templated A8XX emitter; PR #97 adds macOS 27.3 Liquid Glass SYSMEM FBF & XR10 optimizations. |
| [`snwct/NativeMetal_SM8750`](https://github.com/snwct/NativeMetal_SM8750) | SM8750 / A830 | Active SM8750 fork of NativeMetal integrating `pm4-a830`, `with_gfx_compute` `libnir.a`, and macOS 27.3 fixes (`b3b2d7a` chip_id derivation from `fn->_device`). |
| [`UniXNU/DarwinBoot`](https://github.com/UniXNU/DarwinBoot) (`28bf7ae`) | UEFI Loader | `DarwinDynamicHighWindowSize` (spans full high DDR bank up to 16 GiB!), `32 MiB` 16K L2 kernel alignment (`65b337a`), `ExitBootServices` hardening (`44dd5f0`). |
| [`UniXNU/Adreno740`](https://github.com/UniXNU/Adreno740) (`7bc4d61`) | Kernel GPU | `29ae992` (16K/4K hybrid, Method 21 `SubmitManifestFlex`, `STAT` page), `1a52bb3` (default `owned_coherent`), **`7bc4d61` (disable IFPC `CP_SET_MARKER 0x101` before context reset / SMMU table switch)**. |

## Critical Pitfalls Avoided Day 1

1. **Full 12 GiB RAM (`window-outside-memory-adoption` + PR #388)**
   - Without **UniXNU PR #388** (`0030-upstream-pr388-outside-memory-cache-sync.patch`), `cache_sync_page()` tests only `isphysmem(paddr)` (boot window) and falls back to single-CPU set/way D-cache flush on adopted low-bank pages — causing random SMP cache coherency corruption!
   - Fixed by testing `isphysmem(paddr) || pmap_valid_page(pp)`.
2. **WCN7860 Wi-Fi DMA Overlap with UEFI `DXE_Heap`**
   - `wuji_wifi_dma` uses fixed `0xB0000000..0xB8000000` (128 MiB), which overlaps `DXE_Heap` (`0xB00F0000..0xC3290000`, marked `Conv` in UEFI MemoryMap).
   - Without `owned_memory_outside_reserved = ["0xb0000000:0x8000000", "0xd0000000:0x70000"]`, outside-memory adoption hands Wi-Fi DMA pages directly to XNU VM.
3. **`wimg_to_pte()` Missing `pa_valid(pa)` on macOS**
   - `UniXNU-main`'s macOS `pmap.c` checked only `is_dram_addr(pa)` for `VM_WIMG_WCOMB`. Our `0016-wuji-sm8850-dma-nc.patch` restores `|| pa_valid(pa)` alongside the 4 SM8850 low-DDR carveouts (`cmd-db/SMEM`, `ADSP`, `Wi-Fi DMA`, `AudioReach DMA`).
4. **GPU IFPC Mid-Prologue Collapse (`Adreno740` `7bc4d61`)**
   - `scripts/adreno840/NativeAdrenoRing.cpp` emitted `CP_SET_MARKER(IFPC_DISABLE)` at the *end* of `emitPrologue()`. Moved to the *start* (before context reset/flush/WFI) and bumped `NativeAdrenoRingPrologueWords` from 11 to 13.
5. **`__PRELINK_TEXT` Overflow (`UniXNU` PR #405)**
   - Deep CI workspace paths bloat `__TEXT,__cstring` via `__FILE__`. `.github/workflows/build-macos27.yml` passes `-fmacro-prefix-map` to keep it compact.
6. **GPU Bundle View Auth-Open Bypass (`UniXNU` PR #387)**
   - Included as `0031-upstream-pr387-gpubundle-auth-open.patch` (`mp->mnt_devvp` check).
7. **Duplicate SM8850 `AFF2` Patch**
   - `0004-sm8850-mpidr-aff2-cpu-number.patch` is superseded by upstream `arm64-aff2-mpidr-and-16cpus.patch` and removed from `soc/sm8850/patches/xnu-12377/series`.
8. **Outdated `24A446` vs `26C5035r` ABI Fixtures**
   - Wuji's `scripts/build-gop-legacy-display-27.py` on `ipados27` explicitly rejected `MACOS=True` and referenced `*-24A446.json`. Stage 0 imported the public `26C5035r` fixtures from `UniXNU-sheng`; Stage 1/2 will update `build-gop-legacy-display-27.py` for `26C5035r`.
