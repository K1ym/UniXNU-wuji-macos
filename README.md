# UniXNU-wuji-macos

Native **macOS 27.3 (`26C5035r`, arm64e)** UniXNU device repository for **Lenovo Legion Y700 Gen 5 (Wuji / `TB324ZC`)**:

| Component | Spec |
|---|---|
| SoC | Qualcomm Snapdragon 8 Elite Gen 5 / SM8850 (`canoe` v2, 6+2 Oryon, AFF2 MPIDR) |
| RAM | **12 GiB LPDDR5X** — targeting **full ~10.5–11.2 GiB usable** via Hybrid 16K/4K + dynamic high-bank window + low-DDR adoption |
| Storage | 256 GB UFS 4.0 — reuses existing 48 GiB F2FS-pinned container (`scripts/wuji_ufs_extents.h`), **zero Android userdata wipe** |
| Display | RM693A0 1600×2560 120 Hz DPU direct scanout + VSYNC IRQ |
| GPU | Adreno 840v2 (`0x44050A01`, 18 MiB GMEM, UBWC 6.0) — targeting **native `NativeMetal`** (`AIR -> NIR -> IR3 -> PM4`, zero `metal2vulkan`/Turnip) |
| Connectivity / IO | WCN7860/Peach Wi-Fi 6, BT, Goodix GT9976N touch, dual AW88480 audio, dual AW86937 haptics, ADSP + LSM6DSV IMU |

## Safety Rules
1. **`fastboot.exe boot <pe.img>` RAM boot only** — never `fastboot flash`, never erase/format Android `userdata`, never add `data-reset=1` or `--init-data`.
2. **Zero proprietary leaks** — Apple/Qualcomm binaries, IPSW, `kernel.macho`, GPU bundles live locally or in **PRIVATE** `K1ym/UniXNU-wuji-artifacts` only. Never commit tokens or `UNIXNU_UNIQUE_CHIP_ID`.
3. **USB target lock**: `DLXWUJI00001` (`05AC:12AB`); never unmask SM8850 TLMM summary GIC INTID 240; kernel C/C++ stays `-mgeneral-regs-only`.
4. **Free `macos-26` CI**, single-job staggered `workflow_dispatch` triggers.

## Architecture Highlights
- **Hybrid 16 KiB CPU + 4 KiB GPU** (`[arch] page_size = 16384`, `CONFIG_XNU_ARM64_16K_PAGES=y`, `CONFIG_XNU_NATIVE_CS_HASH_CACHE=n`), with `configs/wuji_macos_4k_defconfig` kept as bisect fallback.
- **Full 12 GiB RAM** (see [docs/RELATED-PROJECTS-AND-PITFALLS.md](docs/RELATED-PROJECTS-AND-PITFALLS.md)):
  - `DarwinBoot` `DarwinDynamicHighWindowSize` dynamically spans the full 10 GiB high DDR bank (`0x880000000..0xB00000000`).
  - `window-outside-memory-adoption.patch` + **UniXNU PR #388** (`0030-upstream-pr388-outside-memory-cache-sync.patch`) + `reclaim-bs=1` adopt free `<4 GiB` DDR safely across all 8 SMP cores.
  - `owned_memory_outside_reserved = ["0xb0000000:0x8000000", "0xd0000000:0x70000"]` shields WCN7860 Wi-Fi DMA (overlaps `DXE_Heap`!) and AudioReach DMA.
- **GPU**: `gpu_backend = "native"` over Wuji's existing `NativeAdreno` ABI v2 kernel driver (patched with `UniXNU/Adreno740` `7bc4d61` IFPC-off-first CP prologue). See [docs/NATIVEMETAL-A840.md](docs/NATIVEMETAL-A840.md).

## Related Projects & Docs
- [docs/RELATED-PROJECTS-AND-PITFALLS.md](docs/RELATED-PROJECTS-AND-PITFALLS.md) — cross-project research, full-12G RAM design, and pitfalls avoided.
- [docs/NATIVEMETAL-A840.md](docs/NATIVEMETAL-A840.md) — Adreno 840v2 (`0x44050A01`) `NativeMetal` porting blueprint.
- Companion iPadOS 27 repo (kept intact): `K1ym/UniXNU-wuji`
- UEFI firmware repo: `K1ym/uefi-wuji` (`wuji` branch)
