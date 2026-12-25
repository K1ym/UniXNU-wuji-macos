# Related Projects, Full-12G RAM Design & Pitfalls Avoided

Updated 2026-12-25 after auditing SM8850P (`iceland` / `OPD2513`), SM8845P (`opd2515`), SM8750 (`erhai` v0.15.0 `TurnipMetal`), and SM8550 (`sheng`) macOS 27.3 (`26C5035r`) ports.

## Reference Projects Surveyed

| Project | SoC / GPU | Key Takeaways for Wuji SM8850 |
|---|---|---|
| [`zhangxucheng018/UniXNU-iceland`](https://github.com/zhangxucheng018/UniXNU-iceland) | **SM8850P / A840** | **Game-changer**: Verified Oryon V3 is **4 KiB-only (`TGran16 = 0`)**! Running macOS 27.3 with **13.50 / 16 GiB RAM**, `iceland-4k-39bit-va.patch`, `iceland-block-descriptor-pac.patch` (`0xC0BB`/`0x6AE1`), `iceland-arm64e-ptmf-workloop.patch`, `iceland-darwin26-lockdown-sysctl.patch`, Adreno 840 `NativeMetal`, UBWC 6.0 144 Hz, WCN7860 Wi-Fi 7! |
| [`KMUIPRO/UniXNU-iceland`](https://github.com/KMUIPRO/UniXNU-iceland) | **SM8850P 12+256** | Exact 12 GB + 256 GB sibling SKU on `26C5035r`; confirmed `owned_memory_size = "0x180000000"` + `excluded_ranges = 64` + `outside_ranges = 64` + `0xb0000000:0x08000000` reserved + `cs-lazy=1` + `boot-payload-release=1`. |
| [`UniXNU/UniXNU`](https://github.com/UniXNU/UniXNU) (`4a9aab7`) | Framework | Already includes **PR #376** (`BOOTSTRAP_TABLE_SIZE=34` on native 4K for >7 GiB RAM!), 77 macOS 27.3 OS patches, `#435` promoted 8 arm64e patches, Spotlight-off, `smbfs`, `FairPlayIOKit`. |
| [`UniXNU/UniXNU-sheng`](https://github.com/UniXNU/UniXNU-sheng) (`5f4c6cc`) | SM8550 / A740 | Primary daily macOS 27.3 reference: public `26C5035r` ABI fixture JSONs, 4 verified `text_fixups`, `aks-keybag=1`, `aks-data-identity=1`, `dpu-vblank=1`. |
| [`GuangYiDing/OPPO-Pad-Mini-macOS-Release`](https://github.com/GuangYiDing/OPPO-Pad-Mini-macOS-Release) | SM8845P / A829 | 8.8" Snapdragon 8 Gen 5 tablet running macOS 27.3; `reclaim-bs=1`, `outside_reserved`, LLCC tuning (`GPU+HTW` + `CPUSS`). |
| [`yzddmr6/onepluspad-2pro-macos`](https://github.com/yzddmr6/onepluspad-2pro-macos) (`v0.15.0`) | SM8750 / A830 | **TurnipMetal** (BSD-2-Clause-Patent, 12,451 LoC, zero `metal2vulkan`): LLVM AIR->NIR->ir3 direct to Mesa Turnip, **MotionMark 1.3.1 = 3,471** (3.4x over 0.14.1), 115 FPS scroll, 24 us submit-wait! Strong reference/fallback alongside `NativeMetal`. |
| [`UniXNU/NativeMetal`](https://github.com/UniXNU/NativeMetal) (PR #93/#97/#98/#99) & [`snwct/NativeMetal_SM8750`](https://github.com/snwct/NativeMetal_SM8750) | A740 → A830 | Native `AIR -> NIR -> IR3 -> PM4`; PR #93 chip-templated A8XX emitter + PR #97 macOS 27.3 Liquid Glass SYSMEM FBF & XR10 fixes. |
| [`UniXNU/DarwinBoot`](https://github.com/UniXNU/DarwinBoot) (`28bf7ae`) | UEFI Loader | `DarwinDynamicHighWindowSize` (spans full high DDR bank up to 16 GiB!), `ExitBootServices` hardening (`44dd5f0`). |
| [`UniXNU/Adreno740`](https://github.com/UniXNU/Adreno740) (`7bc4d61`) | Kernel GPU | **`7bc4d61` (disable IFPC `CP_SET_MARKER 0x101` before context reset/SMMU switch)**, `owned_coherent` default, Method 21 `SubmitManifestFlex`. |

## Critical Pitfalls Avoided Day 1

1. **SM8850/SM8850P Hardware Is 4 KiB-Only (`TGran16 = 0`)**: Earlier Stage 0 draft assumed 16 KiB pages (from SM8550 `sheng`). Hardware verification on `iceland` SM8850P proves Oryon V3 cannot run 16 KiB kernel pages — immediately switched to Native 4 KiB + `0032-sm8850-4k-39bit-va.patch`.
2. **Full ~12 GiB RAM on 4 KiB (`PR #376` + `0032` + `DarwinBoot` + `PR #388`)**: Upstream `BOOTSTRAP_TABLE_SIZE=34` + 47-bit TTBR0 user / 39-bit TTBR1 kernel + `DarwinDynamicHighWindowSize` + `outside-memory-adoption` + `0030` (`pmap_valid_page(pp)` in `cache_sync_page()`).
3. **WCN7860 Wi-Fi DMA Overlap with UEFI `DXE_Heap`**: `0xB0000000..0xB8000000` overlaps `DXE_Heap` (`Conv` in UEFI MemoryMap); explicitly shielded in `owned_memory_outside_reserved`.
4. **`wimg_to_pte()` Missing `pa_valid(pa)` on macOS**: Fixed in `0016-wuji-sm8850-dma-nc.patch`.
5. **Apple arm64e Signed Block Descriptors (`0xC0BB`) & isa (`0x6AE1`)**: Fixed in `0034-iceland-block-descriptor-pac.patch` (upstream LLVM-24 doesn't implement `ptrauth_signed_block_descriptors`).
6. **arm64e PTMF `vfpthunk` Equality in `IOServicePM` / `IOWorkLoop`**: Fixed in `0035-iceland-arm64e-ptmf-workloop.patch` (rebased cleanly on top of upstream `arm64e-workloop-active-eventsource.patch`).
7. **GPU IFPC Mid-Prologue Collapse (`Adreno740` `7bc4d61`)**: Patched in `scripts/adreno840/NativeAdrenoRing.{h,cpp}`.
8. **`__PRELINK_TEXT` Overflow (`PR #405`)**: `-fmacro-prefix-map` enabled in `.github/workflows/build-macos27.yml`.
9. **GPU Bundle View Auth-Open Bypass (`PR #387`)**: Fixed in `0031-upstream-pr387-gpubundle-auth-open.patch`.
10. **Corrupted Base64 JSON Fixtures**: Re-fetched `legacy-display-26C5035r.json` and `hid-event-service-26C5035r.json` via raw GitHub API; all 7 `*-26C5035r.json` validated with `json.loads()`.
11. **`26C5035r` `IOHIDDevice` Slot Shift (334 vs 207) & `13IOAccelerator`**: `scripts/build-gop-legacy-display-27.py` updated to look up `handleOpen` dynamically, skip iPadOS-only `wuji_accel_service.cpp`, guard `wuji_edge::install()`, bind `13IOAccelerator` with `-DXNU_TARGET_OS_OSX=1`, and use `usb-xdci-{BUILD}.json`.
