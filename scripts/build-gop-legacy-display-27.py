#!/usr/bin/env python3
"""Build Lenovo Legion Y700 Wuji (SM8850) board display/GPU/HID/SCMI/COM4 stack for iPadOS 27.0.1 (24A446, arm64e).

Combines audited 24A446 arm64e PAC bindings (IOMobileFramebufferLegacy via legacy-display-24A446.json,
IOHIDDevice via hid-device-24A446.json, IOAcceleratorES via scripts/data/ioaccelerator-base-abi-24A446.json)
with Wuji's verified SM8850 board drivers:
  - GopFramebuffer (NativeLegacyDisplay + NativeGOPPresenter) + wuji_legacy_display_probe.cpp (120 Hz + PERF)
  - AppleKeyStoreState (NativeKeyStoreEvents + wuji_keystore.cpp)
  - Goodix GT9976N SPI DMA touch + physical buttons (wuji_hid_input.cpp + wuji_input_hw.cpp + wuji_goodix_proto.c)
  - Adreno 840v2 (adreno840/*.cpp + wuji_gpu_board.cpp + AdrenoPM4 + ArmSmmu4K)
  - SM8850 PDP-SCMI CPU auto-governor (wuji_scmi_cpufreq.cpp + wuji_scmi_cpufreq_proto.c)
  - DWC3 USB CDC-ACM COM4 console + SM8850 read-only hardware probes (wuji_usb_cdc* + wuji_hw_probes*)

Produces build/native-legacy-display/libNativeLegacyDisplay.late.a (and libNativeLegacyDisplay.a).
"""
import hashlib
import json
import os
from pathlib import Path
import struct
import subprocess
import sys

from kernel_target import ARCH, IOS_VERSION, TRIPLE

BUILD = os.environ.get('UNIXNU_IPSW_BUILD') or '24A446'
MACOS = os.environ.get('UNIXNU_XNU_TARGET') == 'macosx'
if ARCH != 'arm64e' or IOS_VERSION.split('.')[0] != '27' or (BUILD, MACOS) not in (('24A446', False), ('26C5035r', True)):
    raise SystemExit(
        f'build-gop-legacy-display-27.py targets arm64e iPadOS 27 (24A446) or macOS 27.3 (26C5035r); '
        f'got arch={ARCH} ios={IOS_VERSION} build={BUILD} macos={MACOS}'
    )

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS_DIR = Path(__file__).resolve().parent
OUT = ROOT / 'build/native-legacy-display'
OUT.mkdir(parents=True, exist_ok=True)
sys.path.insert(0, str(ROOT / 'kits/XnuPrelink'))

ABI_PATH = SCRIPTS_DIR / f'legacy-display-{BUILD}.json'
HID_ABI_PATH = SCRIPTS_DIR / f'hid-device-{BUILD}.json'
HID_ES_ABI_PATH = SCRIPTS_DIR / f'hid-event-service-{BUILD}.json'
ACCEL_ABI_PATH = ROOT / f'scripts/data/ioaccelerator-base-abi-{BUILD}.json'
AES_ABI_PATH = SCRIPTS_DIR / f'software-aes-{BUILD}.json'
ETH_ABI_PATH = SCRIPTS_DIR / f'net-ether-{BUILD}.json'


def run(cmd, timeout=300, **kw):
    return subprocess.check_output([str(x) for x in cmd], timeout=timeout, **kw)


def require(v, why):
    if not v:
        raise SystemExit(why)


def sha(p):
    return hashlib.sha256(Path(p).read_bytes()).hexdigest()


def find_up(rel):
    """Locate a device-side path relative to UNIXNU_DEVICE or the script directory."""
    env_dev = os.environ.get('UNIXNU_DEVICE')
    candidates = []
    if env_dev:
        candidates.append(Path(env_dev) / rel)
    candidates.append(SCRIPTS_DIR.parent / rel)
    candidates.append(ROOT / rel)
    for c in candidates:
        if c.exists():
            return c
    raise SystemExit(f'Missing required wuji path: {rel} (searched {[str(c) for c in candidates]})')


def discriminator(name):
    """clang ptrauth_string_discriminator: SipHash-2-4 with the fixed key, modulo 0xffff, plus one."""
    mask = (1 << 64) - 1
    rotl = lambda x, b: ((x << b) | (x >> (64 - b))) & mask  # noqa: E731
    key = bytes([0xb5, 0xd4, 0xc9, 0xeb, 0x79, 0x10, 0x4a, 0x79,
                 0x6f, 0xec, 0x8b, 0x1b, 0x42, 0x87, 0x81, 0xd4])
    k0, k1 = struct.unpack('<2Q', key)
    v = [0x736f6d6570736575 ^ k0, 0x646f72616e646f6d ^ k1,
         0x6c7967656e657261 ^ k0, 0x7465646279746573 ^ k1]

    def rounds(n):
        for _ in range(n):
            v[0] = (v[0] + v[1]) & mask; v[1] = rotl(v[1], 13) ^ v[0]; v[0] = rotl(v[0], 32)
            v[2] = (v[2] + v[3]) & mask; v[3] = rotl(v[3], 16) ^ v[2]
            v[0] = (v[0] + v[3]) & mask; v[3] = rotl(v[3], 21) ^ v[0]
            v[2] = (v[2] + v[1]) & mask; v[1] = rotl(v[1], 17) ^ v[2]; v[2] = rotl(v[2], 32)

    data = name.encode()
    full = len(data) & ~7
    for i in range(0, full, 8):
        m = struct.unpack_from('<Q', data, i)[0]
        v[3] ^= m; rounds(2); v[0] ^= m
    b = (len(data) << 56) & mask
    for i, c in enumerate(data[full:]):
        b |= c << (8 * i)
    v[3] ^= b; rounds(2); v[0] ^= b; v[2] ^= 0xff; rounds(4)
    return (v[0] ^ v[1] ^ v[2] ^ v[3]) % 0xffff + 1


def macho(data):
    """Load commands, segments and sections of an arm64e relocatable object."""
    magic, cpu, _, _, count = struct.unpack_from('<5I', data)
    require(magic == 0xfeedfacf and cpu == 0x100000c, 'arm64e Mach-O object expected')
    commands, segments, offset = [], [], 32
    for _ in range(count):
        command, size = struct.unpack_from('<2I', data, offset)
        commands.append((command, offset, size))
        if command == 0x19:
            nsects = struct.unpack_from('<I', data, offset + 64)[0]
            sections = []
            for i in range(nsects):
                at = offset + 72 + 80 * i
                va, length, fileoff = struct.unpack_from('<QQI', data, at + 32)
                sections.append({
                    'name': data[at:at + 16].rstrip(b'\0').decode(),
                    'va': va, 'size': length, 'fileoff': fileoff, 'command_offset': at,
                })
            segments.append({'sections': sections})
        offset += size
    return {'commands': commands, 'segments': segments}


def object_symbols(data):
    commands = macho(data)['commands']
    st = next(p for c, p, _ in commands if c == 2)
    sy, count, strings, _ = struct.unpack_from('<4I', data, st + 8)
    found = []
    for i in range(count):
        ix, kind, _, _, va = struct.unpack_from('<IBBHQ', data, sy + i * 16)
        found.append((data[strings + ix:data.index(b'\0', strings + ix)].decode(), va, kind))
    return found


def object_vtable(data, found, vt_name, count):
    im = macho(data)
    vt_va = next(va for name, va, _ in found if name == vt_name)
    entries = {}
    for seg in im['segments']:
        for sec in seg['sections']:
            if sec['va'] <= vt_va < sec['va'] + sec['size']:
                ro, rc = struct.unpack_from('<2I', data, sec['command_offset'] + 56)
                for i in range(rc):
                    offset, bits = struct.unpack_from('<2I', data, ro + i * 8)
                    if bits >> 27 & 1 and bits >> 25 & 3 == 3 and bits >> 28 == 11:
                        word = struct.unpack_from('<Q', data, sec['fileoff'] + offset)[0]
                        entries[sec['va'] + offset] = (found[bits & 0xffffff][0], word)
    return [entries.get(vt_va + 16 + i * 8) for i in range(count)]


def emit_pac_bindings(prefix, bindings, data_syms, sdk):
    text, addresses = '.text\n.p2align 2\n', ''
    for name, va in sorted(bindings.items()):
        if name in data_syms:
            addresses += f'.globl {name}\n.set {name}, {va:#x}\n'
        else:
            addresses += f'.globl {name}.original\n.set {name}.original, {va:#x}\n'
            text += f'.globl {name}\n{name}:\n bti c\n b {name}.original\n'
    bind_s = OUT / f'{prefix}-bindings.S'
    addr_s = OUT / f'{prefix}-addresses.S'
    bind_o = OUT / f'{prefix}-bindings.o'
    addr_o = OUT / f'{prefix}-addresses.o'
    bind_s.write_text(text)
    addr_s.write_text(addresses)
    run(['xcrun', 'clang', '-target', TRIPLE, '-isysroot', sdk, '-c', bind_s, '-o', bind_o])
    run(['xcrun', 'clang', '-target', TRIPLE, '-isysroot', sdk, '-c', addr_s, '-o', addr_o])
    return [bind_o, addr_o]


# ==============================================================================
# 1. IOMobileFramebufferLegacy (24A446 arm64e PAC ABI) + NativeLegacyDisplay
# ==============================================================================
abi = json.loads(ABI_PATH.read_text())
BASE = abi.get('base_slots', 168)
slide = int(abi['collection_slide'], 16)
slots = [(int(t, 16), int(d, 16)) for t, d in abi['slots']]
D, R, N = abi['display'], abi['request'], abi.get('notify', {})

PROTOTYPES = abi.get('prototypes', {
    'isMainDisplay': 'bool isMainDisplay()',
    'getDotPitch': 'IOReturn getDotPitch(uint32_t *)',
    'supportedFrameInfo': 'IOReturn supportedFrameInfo(uint32_t,uint32_t *,char *,uint32_t *)=0',
    'getDisplayDimensions': 'void getDisplayDimensions(uint32_t *,uint32_t *)',
    'startHardware': 'bool startHardware()',
    'kickSwapQueue': 'void kickSwapQueue()',
    'completeCurrentSwap': 'void completeCurrentSwap()',
    'validateSwap': 'bool validateSwap(const OriginalLegacySwapRequest *)',
    'getRefreshAttributes': 'bool getRefreshAttributes(uint64_t *,bool)',
    'collectCompletionReports': 'IOReturn collectCompletionReports(uint32_t,void *,uint32_t *,uint32_t)=0',
    'applyStateRequest': 'int applyStateRequest(OriginalLegacyStateRequest *,bool)',
    'cancelSwapsAfterTimeout': 'bool cancelSwapsAfterTimeout()',
    'create_default_fb_surface': 'void create_default_fb_surface()',
    'requestPowerChange': 'IOReturn requestPowerChange(uint32_t,void *)',
})
by_slot = {slot: name for name, slot in abi['methods'].items()}
PURE_TARGET = int(abi['pure_target'], 16) if 'pure_target' in abi else slots[214][0]
pure = {i for i, (t, _) in enumerate(slots) if t == PURE_TARGET}

renames = []
for base_name, (name, suffix) in abi['names'].items():
    mangled = f'_ZN25IOMobileFramebufferLegacy{len(name)}{name}{suffix}'
    slot = abi['methods'].get(base_name) or int(base_name[len('opaque'):])
    require(discriminator(mangled) == slots[slot][1], f'Reviewed name {name} diversity mismatch at slot {slot}')
    renames.append(f'#define {base_name} {name}\n')

leaves = ' '.join(f'LEAF({i})' for i in abi['leaves'])
MACOS_CONSTANTS = (
    '#define NATIVE_LEGACY_MACOS 1\n'
    f"static constexpr unsigned kLegacyCurrentSwap={D['current']};\n"
    f"static constexpr unsigned kRequestDropReasons={R.get('drop_reasons', 0)},kRequestSwapInfoA={R.get('swap_info_a', 0)},kRequestSwapInfoB={R.get('swap_info_b', 0)};\n"
    f"static constexpr unsigned kLegacySwapInfoTime={D.get('swap_info_time', 0)},kLegacySwapInfoHeld={D.get('swap_info_held', 0)};\n"
    f"static constexpr unsigned kNotifyAsyncReference={N.get('async_reference', 0)},kNotifyMask={N.get('mask', 0)},kNotifyLastTime={N.get('last_time', 0)};\n"
) if MACOS else ''
PROTECTION_DEFINE = '#define NATIVE_LEGACY_PROTECTION_BITS 1\n' if 'protectionBits' in abi['methods'] else ''
header = f'''// SPDX-License-Identifier: BSD-2-Clause-Patent
// Generated by wuji build-gop-legacy-display-27.py from {ABI_PATH.name}.
#pragma once
#include <IOKit/IOService.h>
#include <libkern/libkern.h>
extern "C" OSObject *native_legacy_default_surface_create(OSObject *,uint32_t,uint32_t);
struct OriginalLegacySwapRequest;
struct OriginalLegacyStateRequest {{uint32_t skipRequested,requested,skipPowered,powered;uint8_t changed;uint8_t pad[11];}};
static constexpr unsigned kLegacyVsyncClients={D['vsync_clients']};
static constexpr unsigned kRequestRect0={R['rect0']},kRequestRect1={R['rect1']},kRequestMasks={R['masks']},kRequestOptions={R['options']},kRequestDims={R['dims']},kRequestSurfaces={R['surfaces']},kRequestNext={R['next']};
#define NATIVE_LEGACY_LEAVES(LEAF) {leaves}
#define NATIVE_LEGACY_DEFAULT_SURFACE 1
#define NATIVE_LEGACY_CANCEL_SWAPS 1
{PROTECTION_DEFINE}{MACOS_CONSTANTS}static constexpr unsigned kLegacyDefaultSurface={D['default_surface']};
{''.join(renames)}class IOMobileFramebufferLegacy : public IOService {{
 OSDeclareAbstractStructors(IOMobileFramebufferLegacy)
 unsigned char originalPrivate[{abi['instance_size']}-sizeof(IOService)];
public:
 bool installDefaultSurface(uint32_t width,uint32_t height) {{
  auto self=reinterpret_cast<unsigned char *>(this);
  OSObject *root=nullptr,*surface=nullptr;
  memcpy(&surface,self+kLegacyDefaultSurface,sizeof(surface));
  if(surface)return true;
  memcpy(&root,self+{D['surface_root']},sizeof(root));
  if(!root)return false;
  surface=native_legacy_default_surface_create(root,width,height);
  if(!surface)return false;
  memcpy(self+kLegacyDefaultSurface,&surface,sizeof(surface));
  return true;
 }}
 void installBootDimensions(uint32_t width,uint32_t height) {{
  memcpy(reinterpret_cast<unsigned char *>(this)+{D['width']},&width,4);
  memcpy(reinterpret_cast<unsigned char *>(this)+{D['height']},&height,4);
 }}
 const OriginalLegacySwapRequest *pendingSwapRequest() const {{
  const OriginalLegacySwapRequest *request=nullptr;
  memcpy(&request,reinterpret_cast<const unsigned char *>(this)+{D['head']},sizeof(request));
  return request;
 }}
 const OriginalLegacySwapRequest *queuedAfter(const OriginalLegacySwapRequest *request) const {{
  if(!request)return nullptr;
  const OriginalLegacySwapRequest *next=nullptr;
  memcpy(&next,reinterpret_cast<const unsigned char *>(request)+kRequestNext,sizeof(next));
  return next;
 }}
 bool activateOnlyPendingSwap(const OriginalLegacySwapRequest *request) {{
  auto self=reinterpret_cast<unsigned char *>(this);
  auto bytes=reinterpret_cast<const unsigned char *>(request);
  const void *current=nullptr,*head=nullptr,*tail=nullptr,*next=nullptr,*previous=nullptr;
  memcpy(&current,self+{D['current']},8);memcpy(&head,self+{D['head']},8);memcpy(&tail,self+{D['tail']},8);
  if(!request || current || head!=request)return false;
  memcpy(&next,bytes+{R['next']},8);memcpy(&previous,bytes+{R['prev']},8);
  if(previous!=self+{D['head']})return false;
  if(next) {{
   const void *link=self+{D['head']};
   memcpy(const_cast<unsigned char *>(reinterpret_cast<const unsigned char *>(next))+{R['prev']},&link,8);
  }} else if(tail!=bytes+{R['next']})return false;
  memcpy(self+{D['current']},&request,8);
  if(next) {{memcpy(self+{D['head']},&next,8);}}
  else {{const void *empty=nullptr,*emptyTail=self+{D['head']};memcpy(self+{D['head']},&empty,8);memcpy(self+{D['tail']},&emptyTail,8);}}
  return true;
 }}
 void free() override;
 bool init(OSDictionary *properties=nullptr) override;
 IOReturn setProperties(OSObject *) override;
 void systemWillShutdown(IOOptionBits) override;
 IOService *probe(IOService *,SInt32 *) override;
 bool start(IOService *) override;
 void stop(IOService *) override;
 IOWorkLoop *getWorkLoop() const override;
 IOReturn newUserClient(task_t,void *,UInt32,IOUserClient **) override;
 IOReturn setPowerState(unsigned long,IOService *) override;
'''
for i in range(BASE, len(slots)):
    if i in by_slot:
        header += f' virtual {PROTOTYPES[by_slot[i]]};\n'
    elif i in pure:
        header += f' virtual __attribute__((noreturn)) void opaque{i}()=0;\n'
    else:
        header += f' virtual __attribute__((deprecated("Unclassified ABI"))) void opaque{i}();\n'
header += f'}};\nstatic_assert(sizeof(IOMobileFramebufferLegacy)=={abi["instance_size"]},"Original 24A446 instance size");\n'
(OUT / 'OriginalLegacyFramebufferABI.h').write_text(header)

# ==============================================================================
# 2. Compiler helpers matching XNU's arm64e kernel build record
# ==============================================================================
rec_cpp = json.loads((ROOT / 'build/xnu/ios-obj/DEVELOPMENT_ARM64_BCM2837/iokit/DEVELOPMENT/IOPlatformExpert.cpo.json').read_text().strip().rstrip(','))
rec_c = json.loads((ROOT / 'build/xnu/ios-obj/DEVELOPMENT_ARM64_BCM2837/osfmk/DEVELOPMENT/startup.o.json').read_text().strip().rstrip(','))


def compile_cpp(src, dst, extra=(), size_opt=True):
    cmd, args, i = [], rec_cpp['arguments'], 0
    while i < len(args):
        v = args[i]
        if v == rec_cpp['file']:
            cmd.append(str(src))
        elif v == '-o':
            cmd += ['-o', str(dst)]
            i += 1
        elif v in ('-MF', '-MT', '-MJ'):
            i += 1
        elif v == '-Xclang' and args[i + 1].startswith('-W'):
            i += 1
        elif size_opt and v.startswith('-O') and len(v) <= 5:
            pass
        elif not v.startswith('-W'):
            cmd.append(v)
        i += 1
    if size_opt:
        cmd += ['-Oz', '-mno-outline']
    cmd += ['-Wall', '-Wextra', '-Werror', '-Wno-unused-parameter', '-Wno-unnecessary-virtual-specifier',
            '-Wno-c99-designator', '-Wno-reorder-init-list', '-Wno-deprecated-enum-enum-conversion',
            '-Wno-missing-designated-field-initializers', '-Wno-deprecated-volatile', '-Wno-unused-function', '-Wno-overloaded-virtual',
            '-I', str(ROOT / '.cache/xnu-work/osfmk'), '-I', str(SCRIPTS_DIR), '-I', str(OUT), *extra]
    run(cmd, cwd=rec_cpp['directory'])


def compile_c(src, dst, extra=(), size_opt=True):
    cmd, args, i = [], rec_c['arguments'], 0
    while i < len(args):
        v = args[i]
        if v == rec_c['file']:
            cmd.append(str(src))
        elif v in ('-o', '-MF', '-MT', '-MJ'):
            if v == '-o':
                cmd += ['-o', str(dst)]
            i += 1
        elif v == '-Xclang' and args[i + 1].startswith('-W'):
            i += 1
        elif size_opt and v.startswith('-O') and len(v) <= 5:
            pass
        elif not v.startswith('-W'):
            cmd.append(v)
        i += 1
    if size_opt:
        cmd += ['-Oz', '-mno-outline']
    cmd += ['-Wall', '-Wextra', '-Werror', '-mgeneral-regs-only', '-Wno-unused-parameter',
            '-Wno-missing-designated-field-initializers', '-Wno-deprecated-volatile', '-Wno-unused-function', '-Wno-overloaded-virtual',
            '-I', str(ROOT / '.cache/xnu-work/osfmk'), '-I', str(SCRIPTS_DIR), '-I', str(OUT), *extra]
    run(cmd, cwd=rec_c['directory'])

# Patch a Wuji copy of NativeLegacyDisplay.cpp (leaves upstream UniXNU checkout clean):
#   - Override slot 241 (requestPowerChange) -> wuji_display_power_changed() for instant sleep/wake backlight.
#   - Redirect direct scanout (dpu-scanout=1/2) from hardcoded SM8550 DPU 9.2 (0xae01000) to SM8850 DPU 13.0
#     (wuji_dpu_direct.cpp) with fail-safe auto-rollback to fb-gpu=1.
gop_dir = ROOT / 'drivers/GopFramebuffer'
disp_text = (gop_dir / 'NativeLegacyDisplay.cpp').read_text()
disp_patches = [
    (
        'extern "C" void native_legacy_pm_observed(unsigned,IOReturn,unsigned long);',
        'extern "C" void native_legacy_pm_observed(unsigned,IOReturn,unsigned long);\n'
        'extern "C" void wuji_display_power_changed(uint32_t state,int32_t status);\n'
        'extern "C" void wuji_backlight_note_frame(void);\n'
        'extern "C" void adreno830_dcvs_late_frame(uint32_t late_us);\n'
        'extern "C" void adreno830_dcvs_display_wait(void);\n'
        'extern "C" void adreno830_dcvs_vsync(void);\n'
        'struct wuji_dpu_vsync_snap {\n'
        '    uint64_t abs_time,cont_time,count;\n'
        '    uint32_t frame,rdptr,dt_last_us,dt_min_us,dt_max_us,spurious,storm_tripped,mode;\n'
        '};\n'
        'extern "C" bool wuji_dpu_direct_start(uint64_t panel_pa,uint32_t width,uint32_t height,uint32_t stride,uint32_t mode);\n'
        'extern "C" bool wuji_dpu_flip(uint32_t iova,uint32_t stride);\n'
        'extern "C" bool wuji_dpu_flush_pending(uint32_t *raw_flush);\n'
        'extern "C" bool wuji_dpu_faulted(void);\n'
        'extern "C" uint32_t wuji_dpu_vig0_addr(void);\n'
        'extern "C" uint32_t wuji_dpu_panel_iova(void);\n'
        'extern "C" uint32_t wuji_dpu_panel_stride(void);\n'
        'extern "C" int  wuji_dpu_vsync_irq_start(void (*cb)(void *),void *ctx,uint32_t mode);\n'
        'extern "C" void wuji_dpu_vsync_irq_stop(void);\n'
        'extern "C" void wuji_dpu_vsync_irq_set_sleep(bool sleeping);\n'
        'extern "C" bool wuji_dpu_vsync_irq_active(void);\n'
        'extern "C" bool wuji_dpu_vsync_irq_snapshot(struct wuji_dpu_vsync_snap *out);\n'
        'extern "C" volatile uint32_t wuji_display_hw_vsync_diag[4];\n'
        'extern "C" volatile uint32_t pagani_screen_state;'
    ),
    (
        '    IOMemoryMap *mdpMap=nullptr;\n    volatile uint32_t *mdp=nullptr;\n',
        ''
    ),
    (
        '        if(!ml && !directBoot && mdp && pool[entry].iova && mdp[(kVig[0]+0x14)/4]==pool[entry].iova)',
        '        if(!ml && !directBoot && pool[entry].iova && wuji_dpu_vig0_addr()==pool[entry].iova)'
    ),
    (
        '    static constexpr uint32_t kVig[2]={0x4000,0x6000},kCtlFlush=0x15018,kBootIova=0xb8000000U,kBootStride=0x2fa0;\n',
        ''
    ),
    (
        '    void startDirect() {\n'
        '        unsigned mode=2;PE_parse_boot_argn("dpu-scanout",&mode,sizeof(mode));\n'
        '        if(mode<2 || !&native_ufs_dpu_map || !&native_ufs_dpu_state || !(native_ufs_dpu_state>>31) || !primary) {\n'
        '            publishOneLayer();return;\n'
        '        }\n'
        '        IODeviceMemory *memory=IODeviceMemory::withRange(0xae01000,0x8f000);\n'
        '        mdpMap=memory?memory->map(kIOMapAnywhere|kIOMapInhibitCache):nullptr;\n'
        '        if(memory)memory->release();\n'
        '        IOWorkLoop *loop=getWorkLoop();\n'
        '        latchTimer=loop?IOTimerEventSource::timerEventSource(this,&NativeLegacyDisplay::latchFired):nullptr;\n'
        '        fenceTimer=loop?IOTimerEventSource::timerEventSource(this,&NativeLegacyDisplay::fenceFired):nullptr;\n'
        '        const bool addedFence=fenceTimer && loop && loop->addEventSource(fenceTimer)==kIOReturnSuccess;\n'
        '        const bool addedLatch=addedFence && latchTimer && loop->addEventSource(latchTimer)==kIOReturnSuccess;\n'
        '        if(!mdpMap || !addedLatch) {\n'
        '            if(addedLatch)loop->removeEventSource(latchTimer);\n'
        '            if(addedFence)loop->removeEventSource(fenceTimer);\n'
        '            OSSafeReleaseNULL(mdpMap);OSSafeReleaseNULL(latchTimer);OSSafeReleaseNULL(fenceTimer);\n'
        '            publishOneLayer();return;\n'
        '        }\n'
        '        mdp=reinterpret_cast<volatile uint32_t *>(mdpMap->getVirtualAddress());',
        '    void startDirect() {\n'
        '        unsigned mode=0;PE_parse_boot_argn("dpu-scanout",&mode,sizeof(mode));\n'
        '        if(mode<1 || !primary) {\n'
        '            publishOneLayer();removeProperty("IOMFBDisableFlip");return;\n'
        '        }\n'
        '        PE_Video v={};uint32_t dw=0,dh=0;getDisplayDimensions(&dw,&dh);\n'
        '        if(PE_current_console(&v) || !wuji_dpu_direct_start(v.v_baseAddr,dw,dh,uint32_t(v.v_rowBytes),mode)) {\n'
        '            publishOneLayer();removeProperty("IOMFBDisableFlip");return;\n'
        '        }\n'
        '        if(mode<2 || !(native_ufs_dpu_state>>31)) {\n'
        '            publishOneLayer();removeProperty("IOMFBDisableFlip");return;\n'
        '        }\n'
        '        IOWorkLoop *loop=getWorkLoop();\n'
        '        latchTimer=loop?IOTimerEventSource::timerEventSource(this,&NativeLegacyDisplay::latchFired):nullptr;\n'
        '        fenceTimer=loop?IOTimerEventSource::timerEventSource(this,&NativeLegacyDisplay::fenceFired):nullptr;\n'
        '        const bool addedFence=fenceTimer && loop && loop->addEventSource(fenceTimer)==kIOReturnSuccess;\n'
        '        const bool addedLatch=addedFence && latchTimer && loop->addEventSource(latchTimer)==kIOReturnSuccess;\n'
        '        if(!addedLatch) {\n'
        '            if(addedLatch)loop->removeEventSource(latchTimer);\n'
        '            if(addedFence)loop->removeEventSource(fenceTimer);\n'
        '            OSSafeReleaseNULL(latchTimer);OSSafeReleaseNULL(fenceTimer);\n'
        '            publishOneLayer();removeProperty("IOMFBDisableFlip");return;\n'
        '        }'
    ),
    (
        '            OSSafeReleaseNULL(mdpMap);OSSafeReleaseNULL(latchTimer);OSSafeReleaseNULL(fenceTimer);\n'
        '            mdp=nullptr;',
        '            OSSafeReleaseNULL(latchTimer);OSSafeReleaseNULL(fenceTimer);'
    ),
    (
        '        for(uint32_t vig:kVig){mdp[(vig+0x14)/4]=iova;mdp[(vig+0x24)/4]=effStride&0xffff;}\n'
        '        __asm__ volatile("dsb sy" ::: "memory");\n'
        '        mdp[kCtlFlush/4]=0x3;\n'
        '        __asm__ volatile("dsb sy" ::: "memory");\n'
        '        if(gopHwVblank && &sheng_dpu_vblank_arm)sheng_dpu_vblank_arm(true);',
        '        if(!wuji_dpu_flip(iova,effStride)){directOn=false;directBoot=true;shownSlot=-1;}'
    ),
    (
        '        if(!fenceSince){fenceSince=mach_absolute_time();__atomic_store_n(&native_legacy_last_display_wait,fenceSince,__ATOMIC_RELAXED);native_legacy_direct[9]=native_legacy_direct[9]+1;stat(6);note(2,-1,request);if(&sheng_gpu_note_display_wait)sheng_gpu_note_display_wait();}\n'
        '        uint64_t ns=0;absolutetime_to_nanoseconds(mach_absolute_time()-fenceSince,&ns);\n'
        '        if(ns>=250000000ull && !fenceSlow) {\n'
        '            gpuTraceEvent(GpuTraceDisplayFence,0,traceId(request),2,fenceTarget,submitted,retired,ns,detail[0],detail[1],detail[2]);\n'
        '            native_legacy_direct[12]=native_legacy_direct[12]+1;\n'
        '            fenceSlow=true;\n'
        '        }\n'
        '        gpuTraceEvent(GpuTraceDisplayFence,0,traceId(request),known?3:4,fenceTarget,submitted,retired,ns,detail[0],detail[1],detail[2]);\n'
        '        const bool useIrq=gopFenceIrq && known && fenceCaptured && fenceWakeSource && &native_adreno_arm_display_watch;\n'
        '        if(useIrq && fenceTimer) {\n'
        '            const bool useSurf=gopSurfaceFence && e1HaveSurf && !(e1Flags&((1u<<0)|(1u<<4)));\n'
        '            fenceWatchArmed=true;\n'
        '            native_adreno_arm_display_watch(e1SurfTarget[0],e1SurfTarget[1],fenceTarget,useSurf);\n'
        '            fenceTimer->setTimeoutUS(12000);\n'
        '        } else if(fenceTimer) {',
        '        if(!fenceSince){fenceSince=mach_absolute_time();__atomic_store_n(&native_legacy_last_display_wait,fenceSince,__ATOMIC_RELAXED);native_legacy_direct[9]=native_legacy_direct[9]+1;stat(6);note(2,-1,request);if(&sheng_gpu_note_display_wait)sheng_gpu_note_display_wait();}\n'
        '        uint64_t ns=0;absolutetime_to_nanoseconds(mach_absolute_time()-fenceSince,&ns);\n'
        '        if(ns>=250000000ull && !fenceSlow) {\n'
        '            gpuTraceEvent(GpuTraceDisplayFence,0,traceId(request),2,fenceTarget,submitted,retired,ns,detail[0],detail[1],detail[2]);\n'
        '            native_legacy_direct[12]=native_legacy_direct[12]+1;\n'
        '            fenceSlow=true;\n'
        '        }\n'
        '        gpuTraceEvent(GpuTraceDisplayFence,0,traceId(request),known?3:4,fenceTarget,submitted,retired,ns,detail[0],detail[1],detail[2]);\n'
        '        const bool useIrq=gopFenceIrq && known && fenceCaptured && fenceWakeSource && &native_adreno_arm_display_watch;\n'
        '        if(useIrq && fenceTimer) {\n'
        '            const bool useSurf=gopSurfaceFence && e1HaveSurf && !(e1Flags&((1u<<0)|(1u<<4)));\n'
        '            fenceWatchArmed=true;\n'
        '            native_adreno_arm_display_watch(e1SurfTarget[0],e1SurfTarget[1],fenceTarget,useSurf);\n'
        '            fenceTimer->setTimeoutUS(1000);\n'
        '        } else if(fenceTimer) {'
    ),
    (
        '        if(!fenceSince) {fenceSince=mach_absolute_time();__atomic_store_n(&native_legacy_last_display_wait,fenceSince,__ATOMIC_RELAXED);native_legacy_direct[9]=native_legacy_direct[9]+1;stat(6);note(2,-1,request);if(&sheng_gpu_note_display_wait)sheng_gpu_note_display_wait();}\n'
        '        uint64_t ns=0;absolutetime_to_nanoseconds(mach_absolute_time()-fenceSince,&ns);\n'
        '        if(ns>=250000000ull && !fenceSlow) {\n'
        '            gpuTraceEvent(GpuTraceDisplayFence,0,traceId(request),2,fenceTarget,submitted,retired,ns,detail[0],detail[1],detail[2]);\n'
        '            native_legacy_direct[12]=native_legacy_direct[12]+1;\n'
        '            fenceSlow=true;\n'
        '        }\n'
        '        gpuTraceEvent(GpuTraceDisplayFence,0,traceId(request),known?3:4,fenceTarget,submitted,retired,ns,detail[0],detail[1],detail[2]);\n'
        '        const bool useIrq=gopFenceIrq && known && fenceCaptured && fenceWakeSource && &native_adreno_arm_display_watch;\n'
        '        if(useIrq && fenceTimer) {\n'
        '            const bool useSurf=gopSurfaceFence && e1HaveSurf && !(e1Flags&((1u<<0)|(1u<<4)));\n'
        '            fenceWatchArmed=true;\n'
        '            native_adreno_arm_display_watch(e1SurfTarget[0],e1SurfTarget[1],fenceTarget,useSurf);\n'
        '            fenceTimer->setTimeoutUS(12000);\n'
        '        } else if(fenceTimer) {',
        '        if(!fenceSince) {fenceSince=mach_absolute_time();__atomic_store_n(&native_legacy_last_display_wait,fenceSince,__ATOMIC_RELAXED);native_legacy_direct[9]=native_legacy_direct[9]+1;stat(6);note(2,-1,request);if(&sheng_gpu_note_display_wait)sheng_gpu_note_display_wait();}\n'
        '        uint64_t ns=0;absolutetime_to_nanoseconds(mach_absolute_time()-fenceSince,&ns);\n'
        '        if(ns>=250000000ull && !fenceSlow) {\n'
        '            gpuTraceEvent(GpuTraceDisplayFence,0,traceId(request),2,fenceTarget,submitted,retired,ns,detail[0],detail[1],detail[2]);\n'
        '            native_legacy_direct[12]=native_legacy_direct[12]+1;\n'
        '            fenceSlow=true;\n'
        '        }\n'
        '        gpuTraceEvent(GpuTraceDisplayFence,0,traceId(request),known?3:4,fenceTarget,submitted,retired,ns,detail[0],detail[1],detail[2]);\n'
        '        const bool useIrq=gopFenceIrq && known && fenceCaptured && fenceWakeSource && &native_adreno_arm_display_watch;\n'
        '        if(useIrq && fenceTimer) {\n'
        '            const bool useSurf=gopSurfaceFence && e1HaveSurf && !(e1Flags&((1u<<0)|(1u<<4)));\n'
        '            fenceWatchArmed=true;\n'
        '            native_adreno_arm_display_watch(e1SurfTarget[0],e1SurfTarget[1],fenceTarget,useSurf);\n'
        '            fenceTimer->setTimeoutUS(1000);\n'
        '        } else if(fenceTimer) {'
    ),
    (
        '        const uint32_t flush=mdp?mdp[kCtlFlush/4]:0u;\n',
        '        uint32_t flush=0u;\n'
        '        bool wujiPending=wuji_dpu_flush_pending(&flush);\n'
        '        if(wuji_dpu_faulted()){directOn=false;directBoot=true;shownSlot=-1;}\n'
    ),
    (
        '            } else if(!counterPending) {\n'
        '                pending=(flush&0x3)!=0;\n',
        '            } else if(!counterPending) {\n'
        '                pending=wujiPending;\n'
    ),
    (
        '        uint32_t bootIova=kBootIova;\n'
        '        uint32_t bootStride=kBootStride;',
        '        uint32_t bootIova=wuji_dpu_panel_iova();\n'
        '        uint32_t bootStride=wuji_dpu_panel_stride();'
    ),
    (
        '        if(!ml && nativeFull && directOn && !half && !gpuBypass && !latchRequest) {',
        '        wuji_backlight_note_frame();\n        if(!ml && nativeFull && directOn && !half && !gpuBypass && !latchRequest) {'
    ),
    # Hook Wuji sleep/wake into setPowerState() — macOS 27.3 (26C5035r) IOMobileFramebufferLegacy has no requestPowerChange slot.
    (
        '        IOReturn status=IOMobileFramebufferLegacy::setPowerState(ordinal,device);',
        '        if(ordinal==0)wuji_dpu_vsync_irq_set_sleep(true);\n'
        '        IOReturn status=IOMobileFramebufferLegacy::setPowerState(ordinal,device);'
    ),
    (
        '        native_legacy_pm_observed(4,status,ordinal);return status;',
        '        wuji_display_power_changed(uint32_t(ordinal),status);\n'
        '        if(ordinal==0) {\n'
        '            if(IOWorkLoop *loop=getWorkLoop()) {\n'
        '                loop->runAction([](OSObject *owner,void *,void *,void *,void *)->IOReturn {\n'
        '                    auto *d=static_cast<NativeLegacyDisplay *>(owner);\n'
        '                    if(d->vsyncTimer){d->vsyncTimer->cancelTimeout();d->vsyncArmed=false;}\n'
        '                    return kIOReturnSuccess;\n'
        '                },this);\n'
        '            } else if(vsyncTimer) {\n'
        '                vsyncTimer->cancelTimeout();vsyncArmed=false;\n'
        '            }\n'
        '        } else if(ordinal==1) {\n'
        '            wuji_dpu_vsync_irq_set_sleep(false);\n'
        '        }\n'
        '        native_legacy_pm_observed(4,status,ordinal);return status;'
    ),
    (
        '                if(us>=8000)native_legacy_direct[13]=native_legacy_direct[13]+1;\n            }\n            if(e1HaveSurf) {\n                uint16_t f=e1Flags;\n                if(gopSurfaceFence)f|=(1u<<6);\n                if(gopSurfaceFence && !globalDone){f|=(1u<<5);',
        '                if(us>=3500)adreno830_dcvs_late_frame(us);\n                if(us>=8000)native_legacy_direct[13]=native_legacy_direct[13]+1;\n            }\n            if(e1HaveSurf) {\n                uint16_t f=e1Flags;\n                if(gopSurfaceFence)f|=(1u<<6);\n                if(gopSurfaceFence && !globalDone){f|=(1u<<5);'
    ),
    (
        '                if(us>=8000)native_legacy_direct[13]=native_legacy_direct[13]+1;\n            }\n            if(e1HaveSurf) {\n                uint16_t f=e1Flags;\n                if(gopSurfaceFence)f|=(1u<<6);\n                if(gopSurfaceFence && !globalDone) {',
        '                if(us>=3500)adreno830_dcvs_late_frame(us);\n                if(us>=8000)native_legacy_direct[13]=native_legacy_direct[13]+1;\n            }\n            if(e1HaveSurf) {\n                uint16_t f=e1Flags;\n                if(gopSurfaceFence)f|=(1u<<6);\n                if(gopSurfaceFence && !globalDone) {'
    ),
    (
        '        if(!fenceSince){fenceSince=mach_absolute_time();__atomic_store_n(&native_legacy_last_display_wait,fenceSince,__ATOMIC_RELAXED);native_legacy_direct[9]=native_legacy_direct[9]+1;stat(6);note(2,-1,request);if(&sheng_gpu_note_display_wait)sheng_gpu_note_display_wait();}',
        '        if(!fenceSince){fenceSince=mach_absolute_time();__atomic_store_n(&native_legacy_last_display_wait,fenceSince,__ATOMIC_RELAXED);native_legacy_direct[9]=native_legacy_direct[9]+1;stat(6);note(2,-1,request);adreno830_dcvs_display_wait();if(&sheng_gpu_note_display_wait)sheng_gpu_note_display_wait();}'
    ),
    (
        '        if(!fenceSince) {fenceSince=mach_absolute_time();__atomic_store_n(&native_legacy_last_display_wait,fenceSince,__ATOMIC_RELAXED);native_legacy_direct[9]=native_legacy_direct[9]+1;stat(6);note(2,-1,request);if(&sheng_gpu_note_display_wait)sheng_gpu_note_display_wait();}',
        '        if(!fenceSince) {fenceSince=mach_absolute_time();__atomic_store_n(&native_legacy_last_display_wait,fenceSince,__ATOMIC_RELAXED);native_legacy_direct[9]=native_legacy_direct[9]+1;stat(6);note(2,-1,request);adreno830_dcvs_display_wait();if(&sheng_gpu_note_display_wait)sheng_gpu_note_display_wait();}'
    ),
    (
        '    bool vsyncArmed=false,gopVsyncPll=false,gopLatch2Stage=false,latchCoarseWake=false;',
        '    bool vsyncArmed=false,gopVsyncPll=false,gopLatch2Stage=false,latchCoarseWake=false;\n'
        '    IOInterruptEventSource *vsyncIrqEvent;\n'
        '    uint64_t hwVsyncLastCount;\n'
        '    uint32_t hwVsyncActive,hwVsyncFaultHandled,hwLatchIrqHits;\n'
        '    void sampleNotifyQueues() const {\n'
        '        static_assert(kLegacyVsyncClients>=80 && kLegacyVsyncClients+7*16<=sizeof(IOMobileFramebufferLegacy),"notify queue range");\n'
        '        const unsigned char *base=reinterpret_cast<const unsigned char *>(this)+(kLegacyVsyncClients-5*16);\n'
        '        uint32_t mask=0;\n'
        '        for(unsigned t=0;t<12;++t) {\n'
        '            const void *head=nullptr;memcpy(&head,base+t*16,sizeof(head));\n'
        '            if(head)mask|=(1u<<t);\n'
        '        }\n'
        '        __atomic_store_n(&wuji_display_hw_vsync_diag[2],mask,__ATOMIC_RELAXED);\n'
        '    }\n'
        '    static void onWujiVsyncIsrWake(void *ctx) {\n'
        '        auto *d=static_cast<NativeLegacyDisplay *>(ctx);\n'
        '        if(d && d->vsyncIrqEvent)d->vsyncIrqEvent->interruptOccurred(nullptr,nullptr,0);\n'
        '    }\n'
        '    static void wujiVsyncIrqFired(OSObject *owner,IOInterruptEventSource *,int) {\n'
        '        static_cast<NativeLegacyDisplay *>(owner)->onHwVsyncWork();\n'
        '    }\n'
        '    void onHwVsyncWork() {\n'
        '        struct wuji_dpu_vsync_snap snap={};\n'
        '        if(!wuji_dpu_vsync_irq_snapshot(&snap))return;\n'
        '        if(snap.storm_tripped) {\n'
        '            if(!hwVsyncFaultHandled) {\n'
        '                hwVsyncFaultHandled=1;\n'
        '                __atomic_store_n(&hwVsyncActive,0u,__ATOMIC_RELEASE);\n'
        '                if(vsyncIrqEvent)vsyncIrqEvent->disable();\n'
        '                if(vsyncWanted())armVsync();\n'
        '                if(latchRequest)armLatchTimer(false);\n'
        '            }\n'
        '            return;\n'
        '        }\n'
        '        if(!__atomic_load_n(&hwVsyncActive,__ATOMIC_ACQUIRE)) {\n'
        '            __atomic_store_n(&hwVsyncActive,1u,__ATOMIC_RELEASE);\n'
        '            if(vsyncTimer){vsyncTimer->cancelTimeout();vsyncArmed=false;}\n'
        '        }\n'
        '        if((__atomic_load_n(&pagani_screen_state,__ATOMIC_ACQUIRE)&1u)!=0u)return;\n'
        '        if(snap.count && snap.count!=hwVsyncLastCount) {\n'
        '            hwVsyncLastCount=snap.count;\n'
        '            adreno830_dcvs_vsync();\n'
        '            sampleNotifyQueues();\n'
        '            if(vsyncWanted()) {\n'
        '                __atomic_fetch_add(&wuji_display_hw_vsync_diag[3],1u,__ATOMIC_RELAXED);\n'
        '                native_legacy_vsync_notify(this,snap.abs_time,snap.cont_time,vsyncInterval);\n'
        '                native_legacy_vsync_observed(1,vsyncHz);\n'
        '            }\n'
        '            if(timedKickDeferred){timedKickDeferred=false;kickSwapQueue();}\n'
        '        }\n'
        '        if(latchRequest) {\n'
        '            const OriginalLegacySwapRequest *before=latchRequest;\n'
        '            if(latchTimer)latchTimer->cancelTimeout();\n'
        '            hwLatchIrqHits++;\n'
        '            __atomic_store_n(&wuji_display_hw_vsync_diag[0],hwLatchIrqHits,__ATOMIC_RELAXED);\n'
        '            latchTick();\n'
        '            if(latchRequest==before)__atomic_fetch_add(&wuji_display_hw_vsync_diag[1],1u,__ATOMIC_RELAXED);\n'
        '        }\n'
        '    }\n'
        '    void startWujiVsyncIrq() {\n'
        '        uint32_t mode=0;\n'
        '        if(!PE_parse_boot_argn("dpu-vsync-irq",&mode,sizeof(mode)) || mode<1 || mode>4)return;\n'
        '        if(vsyncIrqEvent)return;\n'
        '        IOWorkLoop *loop=getWorkLoop();\n'
        '        if(!loop)return;\n'
        '        vsyncIrqEvent=IOInterruptEventSource::interruptEventSource(this,&NativeLegacyDisplay::wujiVsyncIrqFired);\n'
        '        if(!vsyncIrqEvent)return;\n'
        '        if(loop->addEventSource(vsyncIrqEvent)!=kIOReturnSuccess){OSSafeReleaseNULL(vsyncIrqEvent);return;}\n'
        '        vsyncIrqEvent->enable();\n'
        '        if(wuji_dpu_vsync_irq_start(&NativeLegacyDisplay::onWujiVsyncIsrWake,this,mode)!=0) {\n'
        '            vsyncIrqEvent->disable();\n'
        '            loop->removeEventSource(vsyncIrqEvent);\n'
        '            OSSafeReleaseNULL(vsyncIrqEvent);\n'
        '        }\n'
        '    }\n'
        '    void stopWujiVsyncIrq() {\n'
        '        wuji_dpu_vsync_irq_stop();\n'
        '        __atomic_store_n(&hwVsyncActive,0u,__ATOMIC_RELEASE);\n'
        '        if(vsyncIrqEvent) {\n'
        '            vsyncIrqEvent->disable();\n'
        '            if(IOWorkLoop *loop=getWorkLoop())loop->removeEventSource(vsyncIrqEvent);\n'
        '            OSSafeReleaseNULL(vsyncIrqEvent);\n'
        '        }\n'
        '    }'
    ),
    (
        '    void armLatchTimer(bool initial) {\n'
        '        wakePollArmed=false;\n'
        '        wakePollAttempts=0;\n'
        '        latchSuspended=false;\n'
        '        latchLateLogged=false;\n'
        '        if(!latchTimer)return;',
        '    void armLatchTimer(bool initial) {\n'
        '        wakePollArmed=false;\n'
        '        wakePollAttempts=0;\n'
        '        latchSuspended=false;\n'
        '        latchLateLogged=false;\n'
        '        if(!latchTimer)return;\n'
        '        if(__atomic_load_n(&hwVsyncActive,__ATOMIC_ACQUIRE) && wuji_dpu_vsync_irq_active()) {\n'
        '            latchCoarseWake=false;\n'
        '            latchTimer->setTimeoutUS(initial ? 12000 : 150);\n'
        '            return;\n'
        '        }'
    ),
    (
        '    void armVsync() {\n'
        '        if(!vsyncTimer || vsyncArmed || !vsyncWanted())return;',
        '    void armVsync() {\n'
        '        sampleNotifyQueues();\n'
        '        if((__atomic_load_n(&pagani_screen_state,__ATOMIC_ACQUIRE)&1u)!=0u)return;\n'
        '        if(__atomic_load_n(&hwVsyncActive,__ATOMIC_ACQUIRE) && wuji_dpu_vsync_irq_active())return;\n'
        '        if(!vsyncTimer || vsyncArmed || !vsyncWanted())return;'
    ),
    (
        '    void vsyncTick() {\n'
        '        vsyncArmed=false;',
        '    void vsyncTick() {\n'
        '        vsyncArmed=false;\n'
        '        if((__atomic_load_n(&pagani_screen_state,__ATOMIC_ACQUIRE)&1u)!=0u)return;\n'
        '        if(__atomic_load_n(&hwVsyncActive,__ATOMIC_ACQUIRE) && wuji_dpu_vsync_irq_active())return;'
    ),
    (
        '    void stopVsync() {\n'
        '        removeVblank(__atomic_exchange_n(&vblankOwnerId,0ull,__ATOMIC_ACQ_REL));',
        '    void stopVsync() {\n'
        '        stopWujiVsyncIrq();\n'
        '        removeVblank(__atomic_exchange_n(&vblankOwnerId,0ull,__ATOMIC_ACQ_REL));'
    ),
    (
        '        startVsync();startDirect();\n',
        '        startVsync();startDirect();startWujiVsyncIrq();\n'
    ),
]
for old_s, new_s in disp_patches:
    require(disp_text.count(old_s) == 1, f'NativeLegacyDisplay patch anchor mismatch: {old_s[:80]!r}')
    disp_text = disp_text.replace(old_s, new_s, 1)
disp_src = OUT / 'NativeLegacyDisplay.cpp'
disp_src.write_text(disp_text)
compile_cpp(disp_src, OUT / 'NativeLegacyDisplay.o', extra=('-I', str(gop_dir)), size_opt=False)
obj = OUT / 'NativeLegacyDisplay.o'
raw = obj.read_bytes()
symbols = object_symbols(raw)
compiled = object_vtable(raw, symbols, '__ZTV19NativeLegacyDisplay', len(slots))
require(all(compiled), f'Exact owned {len(slots)}-entry NativeLegacyDisplay vtable')
for i, (name, word) in enumerate(compiled):
    require(word >> 63 and (word >> 48) & 1 and (word >> 49) & 3 == 0 and ((word >> 32) & 0xffff) == slots[i][1],
            f'Slot {i} ({name}) PAC diversity mismatch (want {slots[i][1]:#x})')

family = range(*(int(x, 16) for x in abi['family_text'])) if 'family_text' in abi else range(0xfffffe000a27c000, 0xfffffe000a29a000)
bindings = {name: int(va, 16) + slide for name, va in abi['bindings'].items()}
owned = []
for i, (name, _) in enumerate(compiled):
    if name.startswith(('__ZN19NativeLegacyDisplay', '__ZNK19NativeLegacyDisplay')):
        owned.append(i)
    elif '25IOMobileFramebufferLegacy' in name:
        require(i not in pure, f'Unresolved abstract display slot {i}')
        bindings[name] = slots[i][0] + slide
    else:
        require(i < BASE and slots[i][0] not in family, f'Slot {i} ({name}) not inherited unchanged')
require(pure <= set(owned), 'Every abstract IOMobileFramebufferLegacy slot must be implemented')
undefined = {n for n, _, k in symbols if k == 1 and 'IOMobileFramebufferLegacy' in n}
require(undefined <= set(bindings), 'Unbound display imports: ' + ', '.join(sorted(undefined - set(bindings))))

sdk = run(['xcrun', '--sdk', 'iphoneos', '--show-sdk-path'], text=True).strip()
llvm = Path(run(['brew', '--prefix', 'llvm'], text=True).strip()) / 'bin'

disp_bind_objs = emit_pac_bindings(
    'display', bindings,
    {'__ZN25IOMobileFramebufferLegacy10gMetaClassE', '__ZTV25IOMobileFramebufferLegacy'}, sdk
)
late_disp = OUT / 'NativeLegacyDisplay.late.o'
run([llvm / 'llvm-objcopy', '--remove-section=__DATA,__mod_init_func',
     '--globalize-symbol=__GLOBAL__sub_I_NativeLegacyDisplay.cpp', obj, late_disp])




# ==============================================================================
# 3. 24A446 Default Surface Factory + GopFramebuffer / AppleKeyStoreState / Wuji Probes
# ==============================================================================
support_src = OUT / 'LegacyDisplaySupport27.cpp'
support_src.write_text('''// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <IOKit/IOMemoryDescriptor.h>
#include <libkern/c++/OSDictionary.h>
#include <libkern/c++/OSNumber.h>
extern "C" IOMemoryDescriptor *native_legacy_surface_descriptor(OSObject *);
extern "C" OSObject *native_legacy_surface_create(OSObject *,void *,OSDictionary *);
extern "C" IOReturn native_legacy_surface_allocate(OSObject *);
extern "C" uint64_t native_legacy_surface_width(OSObject *),native_legacy_surface_height(OSObject *);
extern "C" uint64_t native_legacy_surface_stride(OSObject *);
extern "C" uint32_t native_legacy_surface_format(OSObject *),native_legacy_surface_planes(OSObject *);
extern "C" OSObject *native_legacy_default_surface_create(OSObject *root,uint32_t width,uint32_t height) {
    if(!root || !width || !height || width>16384 || height>16384)return nullptr;
    const uint64_t stride=(uint64_t(width)*4+127)&~uint64_t(127);
    const uint64_t bytes=(stride*height+4095)&~uint64_t(4095);
    OSDictionary *properties=OSDictionary::withCapacity(6);
    if(!properties)return nullptr;
    const char *keys[]={"IOSurfaceWidth","IOSurfaceHeight","IOSurfaceBytesPerRow",
                        "IOSurfaceBytesPerElement","IOSurfacePixelFormat","IOSurfaceAllocSize"};
    const uint64_t values[]={width,height,stride,4,0x42475241,bytes};
    bool valid=true;
    for(unsigned i=0;i<6 && valid;++i) {
        OSNumber *number=OSNumber::withNumber(values[i],64);
        valid=number && properties->setObject(keys[i],number);
        if(number)number->release();
    }
    OSObject *surface=valid?native_legacy_surface_create(root,nullptr,properties):nullptr;
    properties->release();
    if(!surface)return nullptr;
    IOReturn status=native_legacy_surface_allocate(surface);
    IOMemoryDescriptor *memory=native_legacy_surface_descriptor(surface);
    valid=status==kIOReturnSuccess && memory && memory->getLength()>=bytes &&
          native_legacy_surface_width(surface)==width && native_legacy_surface_height(surface)==height &&
          native_legacy_surface_stride(surface)==stride && native_legacy_surface_format(surface)==0x42475241 &&
          native_legacy_surface_planes(surface)==0;
    if(!valid){surface->release();return nullptr;}
    return surface;
}
extern "C" uint64_t native_legacy_surface_allocation(OSObject *surface) {
    IOMemoryDescriptor *memory=native_legacy_surface_descriptor(surface);
    return memory?memory->getLength():0;
}
extern "C" {
    /* Strong definitions so ld64 emits ZERO dyld chained-fixup imports (required by XnuPrelink kc_image.py). */
    volatile uint32_t wuji_var_copy_dirs = 0;
    volatile uint32_t wuji_var_copy_files = 0;
    volatile uint32_t wuji_var_copy_links = 0;
    void wuji_print_proc_snapshot(void) {}
    void wuji_hb_arm(void) {}
    char wuji_crash_ring[16][96];
    volatile uint32_t wuji_crash_ring_count = 0;
    char boot_progress_ext[8][48];
    int boot_progress_prepare_scanout(void) { return 1; }
    void boot_progress_cancel_scanout(void) {}
    void boot_progress_stage(const char *) {}
    int boot_progress_pulse_anchor(uintptr_t, uint64_t, unsigned, unsigned, unsigned) { return 0; }

    /* GPU fence hooks are strongly defined in Adreno830Start.cpp; DPU scanout hooks in wuji_dpu_direct.cpp. */
    int native_gpu_trace_enabled(void) { return 0; }
    void native_gpu_trace_record(uint32_t, uint32_t, const uint64_t *, uint32_t) {}
    /* Override NativeLegacyDisplay.cpp weak refresh rate (Y700 RM693A0 120 Hz) to eliminate N_WEAK_DEF. */
    unsigned native_legacy_refresh_hz(void) { return 120U; }

    /* Upstream ArmCpu@13a27d44 optional idle/standby hooks. */
    volatile uint32_t native_external_display_active = 0U;
    volatile uint32_t sheng_system_sleeping = 0U;
    bool sheng_sched_has_active_gpu_render(void) { return false; }

    /* Upstream GopFramebuffer@c24022f0 optional UBWC / IOSurface plane / backlight / vblank / standby hooks. */
    bool native_dpu_ubwc_ready(void) { return false; }
    bool native_dpu_ubwc_companion_matches(uint64_t, const IOMemoryDescriptor *, bool cur_active) { return !cur_active; }
    uint64_t native_legacy_surface_plane_offset(OSObject *, uint32_t) { return 0; }
    uint64_t native_legacy_surface_plane_stride(OSObject *, uint32_t) { return 0; }
    uint64_t native_legacy_surface_plane_width(OSObject *, uint32_t) { return 0; }
    uint64_t native_legacy_surface_plane_height(OSObject *, uint32_t) { return 0; }
    uint64_t native_legacy_surface_plane_element(OSObject *, uint32_t) { return 0; }
    uint64_t native_legacy_surface_plane_size(OSObject *, uint32_t) { return 0; }
    OSObject *native_legacy_surface_copy_value(OSObject *, const char *, uint32_t *) { return nullptr; }
    IOReturn qcom_dsi_backlight_set_level(int32_t) { return kIOReturnUnsupported; }
    IOReturn qcom_dsi_backlight_set_nits(int32_t) { return kIOReturnUnsupported; }
    IOReturn sheng_backlight_set_level(int32_t) { return kIOReturnUnsupported; }
    void sheng_display_standby_notify(bool) {}
    bool sheng_display_standby_mmio_ready(void) { return true; }
    bool sheng_display_standby_wait_awake(void) { return true; }
    int sheng_dpu_vblank_register(void (*)(void *), void *) { return -1; }
    void sheng_dpu_vblank_arm(bool) {}
    uint64_t sheng_dpu_vblank_last_abs(void) { return 0; }
    void sheng_gpu_note_display_wait(void) {}

    /* Upstream RamBlock@847e7207 multi-run UFS readv adapter (must actually read each run via native_ufs_store_read!). */
    struct NativeUfsStoreRun { uint64_t rel; uint32_t blocks; void *dst; };
    int native_ufs_store_read(uint64_t, uint32_t, void *);
    int native_ufs_store_readv(const NativeUfsStoreRun *runs, uint32_t count) {
        if (!runs && count != 0U) return 0;
        for (uint32_t i = 0; i < count; ++i) {
            if (!native_ufs_store_read(runs[i].rel, runs[i].blocks, runs[i].dst)) {
                return 0;
            }
        }
        return 1;
    }

    /* Upstream ArmCpu@13a27d44 optional PSCI idle hook pointers (Wuji uses 0025-wuji-psci-idle.patch directly). */
    void *arm64_platform_idle_enter_hook = nullptr;
    void *arm64_platform_idle_resume_hook = nullptr;

    /* Upstream AppleKeyStoreState@f08daaac optional hooks (-1 preserves built-in XNU_TARGET_OS_OSX macOS defaults). */
    int native_aks_per_user_not_found(void) { return -1; }
    int native_aks_soft_screen_lock(void) { return -1; }
    void native_aks_call_detail(uint32_t, uint32_t, uint64_t, int32_t) {}

    /* Upstream GopFramebuffer@c24022f0 optional dual-ring fence / UBWC companion / scanout slot hooks. */
    bool native_adreno_both_rings_fences(uint32_t *, uint32_t *, uint32_t *, uint32_t *) { return false; }
    void native_adreno_scanout_released(void) {}
    void native_dpu_set_scanout_slot(unsigned, uint64_t) {}
    bool native_dpu_retain_ubwc_companion(uint64_t, IOMemoryDescriptor **, uint32_t *, uint32_t *, uint32_t *, uint32_t *) { return false; }
    bool native_dpu_query_ubwc_surface(uint64_t, uint32_t *, uint32_t *, uint32_t *, uint32_t *) { return false; }
}
''')
compile_cpp(support_src, OUT / 'LegacyDisplaySupport27.o')

print(run(['python3', ROOT / 'scripts/build-arm-driver.py', 'NativeKeyStoreEvents'], text=True), end='')
ks_dir = ROOT / 'build/apple-key-store-state'
ks_late = ks_dir / 'NativeKeyStoreEvents.late.o'
run([llvm / 'llvm-objcopy', '--remove-section=__DATA,__mod_init_func',
     '--globalize-symbol=__GLOBAL__sub_I_NativeKeyStoreEvents.cpp', ks_dir / 'NativeKeyStoreEvents.o', ks_late])

print(run(['python3', ROOT / 'scripts/build-arm-driver.py', 'NativeGOPPresenter'], text=True), end='')
gop_dir = ROOT / 'build/native-gop-presenter'
gop_late = gop_dir / 'NativeGOPPresenter.late.o'
run([llvm / 'llvm-objcopy', '--remove-section=__DATA,__mod_init_func',
     '--globalize-symbol=__GLOBAL__sub_I_NativeGOPPresenter.cpp', gop_dir / 'NativeGOPPresenter.o', gop_late])

board_objs = [
    late_disp, *disp_bind_objs, OUT / 'LegacyDisplaySupport27.o',
    ks_late, gop_late,
]

ath12k_out = OUT / 'ath12k-peach'
ath12k_out.mkdir(parents=True, exist_ok=True)
ath12k_stdout = run([
    'python3', str(SCRIPTS_DIR / 'build-wuji-ath12k.py'),
    '--output', str(ath12k_out),
    '--triple', 'arm64e-apple-ios27.0',
], timeout=600, text=True)
ath12k_objs = [
    Path(line[4:].strip())
    for line in ath12k_stdout.splitlines()
    if line.startswith('OBJ ')
]
require(len(ath12k_objs) >= 100, f'Expected >=100 Ath12kPeach objs, got {len(ath12k_objs)}')
ath12k_inc = ath12k_out / 'include'

qbt_out = OUT / 'qca-bluetooth'
qbt_out.mkdir(parents=True, exist_ok=True)
qbt_stdout = run([
    'python3', str(SCRIPTS_DIR / 'build-wuji-qca-bluetooth.py'),
    '--xnu-tree', str(ROOT),
    '--output', str(qbt_out),
    '--triple', 'arm64e-apple-ios27.0',
], timeout=300, text=True)
qbt_objs = [
    Path(line[4:].strip())
    for line in qbt_stdout.splitlines()
    if line.startswith('OBJ ')
]
require(len(qbt_objs) == 5, f'Expected 5 QcaBluetooth objs, got {len(qbt_objs)}')
qbt_inc = qbt_out / 'include'

for stem in ('wuji_legacy_display_probe', 'wuji_dpu_direct', 'wuji_keystore', 'wuji_scmi_cpufreq',
             'wuji_usb_cdc', 'wuji_hw_probes_io', 'wuji_wcn_power', 'wuji_wifi_pcie', 'wuji_haptics', 'wuji_soccp', 'wuji_fairplay_identity',
             'wuji_adsp_pas', 'wuji_sns_imu', 'wuji_aw88480', 'wuji_audio'):
    dst = OUT / f'{stem}.o'
    probe_extra = (('-DWUJI_MACOS27=1',) if (MACOS and stem == 'wuji_legacy_display_probe') else
                   ('-DWUJI_MACOS=1',) if (MACOS and stem == 'wuji_dpu_direct') else ())
    compile_cpp(SCRIPTS_DIR / f'{stem}.cpp', dst, extra=probe_extra, size_opt=(stem != 'wuji_dpu_direct'))
    board_objs.append(dst)

for stem in ('wuji_goodix_proto', 'wuji_usb_cdc_proto', 'wuji_scmi_cpufreq_proto', 'wuji_hw_probes',
             'wuji_dpu_direct_proto', 'wuji_wifi_proto', 'wuji_ufs_fat16', 'wuji_wifi_dma',
             'wuji_gcc_arbiter', 'wuji_bt_proto', 'wuji_geni_i2c', 'wuji_aw86937', 'wuji_battmgr',
             'wuji_haptics_hw', 'wuji_haptics_patterns',
             'wuji_qcom_smem', 'wuji_qcom_smp2p', 'wuji_qcom_qmp', 'wuji_qcom_rpmh',
             'wuji_qcom_mdt', 'wuji_qcom_glink', 'wuji_qcom_qrtr', 'wuji_adsp_pas_proto',
             'wuji_sensors_smmu', 'wuji_sscpack_fs', 'wuji_fastrpc',
             'wuji_sensors_pb', 'wuji_sensors_ssc',
             'wuji_aw88480_proto', 'wuji_audio_gpr_proto'):
    dst = OUT / f'{stem}.o'
    c_extra = (('-DWUJI_MACOS27=1',) if (MACOS and stem == 'wuji_goodix_proto') else ())
    compile_c(SCRIPTS_DIR / f'{stem}.c', dst, extra=c_extra, size_opt=(stem != 'wuji_dpu_direct_proto'))
    board_objs.append(dst)

bt_obj = OUT / 'wuji_bt.o'
compile_cpp(SCRIPTS_DIR / 'wuji_bt.cpp', bt_obj, extra=('-I', str(qbt_inc)))
board_objs.append(bt_obj)
board_objs.extend(qbt_objs)

wifi_s2_obj = OUT / 'wuji_wifi_stage2.o'
compile_cpp(SCRIPTS_DIR / 'wuji_wifi_stage2.cpp', wifi_s2_obj, extra=('-I', str(ath12k_inc)))
board_objs.append(wifi_s2_obj)

wifi_net_obj = OUT / 'wuji_wifi_net.o'
compile_cpp(SCRIPTS_DIR / 'wuji_wifi_net.cpp', wifi_net_obj, extra=('-I', str(ath12k_inc), '-DWUJI_WIFI_ETHERNET=1'))
board_objs.append(wifi_net_obj)
board_objs.extend(ath12k_objs)

for late_stem in ('wuji_backlight', 'wuji_battery', 'wuji_audio_service'):
    raw_obj = OUT / f'{late_stem}.o'
    late_obj = OUT / f'{late_stem}.late.o'
    compile_cpp(SCRIPTS_DIR / f'{late_stem}.cpp', raw_obj)
    run([llvm / 'llvm-objcopy', '--remove-section=__DATA,__mod_init_func',
         f'--globalize-symbol=__GLOBAL__sub_I_{late_stem}.cpp', raw_obj, late_obj])
    board_objs.append(late_obj)

# ==============================================================================
# 4. Goodix GT9976N SPI DMA Touch + 24A446 IOHIDDevice PAC ABI
# ==============================================================================
geni_src = ROOT / 'drivers/QcomGeniSpi/GeniSpi.c'
geni_obj = OUT / 'GeniSpi.o'
compile_c(geni_src, geni_obj, extra=('-I', str(geni_src.parent)))
board_objs.append(geni_obj)

input_hw_obj = OUT / 'wuji_input_hw.o'
compile_cpp(SCRIPTS_DIR / 'wuji_input_hw.cpp', input_hw_obj, extra=('-I', str(geni_src.parent), *(('-DWUJI_MACOS27=1',) if MACOS else ())))
board_objs.append(input_hw_obj)

hid_abi = json.loads(HID_ABI_PATH.read_text())
hid_slots = [(int(t, 16), int(d, 16)) for t, d in hid_abi['slots']]
hid_pure = {i for i, (t, _) in enumerate(hid_slots) if t == PURE_TARGET}
# Compile wuji_hid_input.cpp against public IOHIDFamily-2238.120.5 headers so Clang emits exact 24A446 PAC diversities!
iohid_repo = ROOT / 'refer/IOHIDFamily'
require(iohid_repo.is_dir(), f'Missing pinned IOHIDFamily headers at {iohid_repo}')
iohid_inc = OUT / 'iohid-inc'
(iohid_inc / 'IOKit').mkdir(parents=True, exist_ok=True)
for src_sub, dst_rel in ((iohid_repo / 'IOHIDFamily', 'IOKit/hid'),
                         (iohid_repo / 'IOHIDSystem/IOKit/hidsystem', 'IOKit/hidsystem')):
    dst_link = iohid_inc / dst_rel
    if dst_link.is_symlink() or dst_link.exists():
        dst_link.unlink()
    dst_link.symlink_to(src_sub.resolve())
mac_sdk = Path(run(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip())
(iohid_inc / 'TargetConditionals.h').write_bytes((mac_sdk / 'usr/include/TargetConditionals.h').read_bytes())
mac_kern_hdrs = mac_sdk / 'System/Library/Frameworks/Kernel.framework/Versions/A/Headers'
hid_obj = OUT / 'wuji_hid_input.o'
compile_cpp(SCRIPTS_DIR / 'wuji_hid_input.cpp', hid_obj,
            extra=('-I', str(iohid_inc), '-idirafter', str(mac_kern_hdrs), '-DWUJI_HID_USE_PUBLIC_IOHID=1', *(('-DWUJI_MACOS27=1',) if MACOS else ())))
hid_raw = hid_obj.read_bytes()
hid_syms = object_symbols(hid_raw)
hid_bindings = {n: int(v, 16) + slide for n, v in hid_abi['bindings'].items()}
by_div = {}
for i, (_, d) in enumerate(hid_slots):
    by_div.setdefault(d, []).append(i)
slot_of = {}
hid_vtables = [n for n, _, k in hid_syms if n.startswith('__ZTV') and k != 1 and '9MetaClassE' not in n]
for vt in hid_vtables:
    for i, ent in enumerate(object_vtable(hid_raw, hid_syms, vt, len(hid_slots))):
        if ent and '11IOHIDDevice' in ent[0]:
            slot_of[ent[0]] = i
# Ensure base IOHIDDevice::handleOpen (slot 91, immediately preceding slot 92 handleClose) is always
# bound into hid-bindings.o for prelink-regression.json, even when WujiHidInput overrides handleOpen
# (-fapple-kext dispatches super::handleOpen via __ZTV11IOHIDDevice rather than a direct symbol ref).
hc_slot = slot_of.get('__ZN11IOHIDDevice11handleCloseEP9IOServicej')
if hc_slot is not None and hc_slot > 0:
    ho_slot = hc_slot - 1
    ho_sym = '__ZN11IOHIDDevice10handleOpenEP9IOServicejPv'
    ho_vt_names = [
        ent[0] for vt in hid_vtables
        for ent in (object_vtable(hid_raw, hid_syms, vt, len(hid_slots))[ho_slot],)
        if ent
    ]
    require(any('handleOpen' in n for n in ho_vt_names),
            f'IOHIDDevice::handleOpen slot {ho_slot} vtable mismatch: {ho_vt_names}')
    hid_bindings.setdefault(ho_sym, hid_slots[ho_slot][0] + slide)

for name in sorted({n for n, _, k in hid_syms if k == 1 and '11IOHIDDevice' in n} - set(hid_bindings)):
    slot = slot_of[name] if name in slot_of else by_div[discriminator(name[1:])][0]
    require(slot not in hid_pure, f'{name}: not an abstract original slot')
    hid_bindings[name] = hid_slots[slot][0] + slide
for vt in hid_vtables:
    entries = object_vtable(hid_raw, hid_syms, vt, len(hid_slots))
    require(all(entries), f'{vt}: expected {len(hid_slots)} IOHIDDevice slots')
    for i, (ename, word) in enumerate(entries):
        require((word >> 63) and ((word >> 48) & 1) and ((word >> 49) & 3 == 0) and (((word >> 32) & 0xffff) == hid_slots[i][1]),
                f'{vt} slot {i} ({ename}) PAC diversity mismatch (want {hid_slots[i][1]:#x})')
hid_bind_objs = emit_pac_bindings('hid', hid_bindings, {'__ZN11IOHIDDevice10gMetaClassE', '__ZTV11IOHIDDevice'}, sdk)
hid_late = OUT / 'wuji_hid_input.late.o'
run([llvm / 'llvm-objcopy', '--remove-section=__DATA,__mod_init_func',
     '--globalize-symbol=__GLOBAL__sub_I_wuji_hid_input.cpp', hid_obj, hid_late])
board_objs += [hid_late, *hid_bind_objs]

# ==============================================================================
# 4b. WujiAccelService (Immediate Landscape Rotation, 24A446 IOHIDEventService PAC ABI)
# ==============================================================================
if MACOS:
    print('HID EventService: using pure-integer macOS 27.3 stub (26C5035r fixture omits accel/gyro/orientation)')
    accel_stub_obj = OUT / 'wuji_accel_service_macos_stub.o'
    compile_cpp(SCRIPTS_DIR / 'wuji_accel_service_macos_stub.cpp', accel_stub_obj, extra=('-I', str(SCRIPTS_DIR)))
    board_objs.append(accel_stub_obj)
    hid_es_bindings = {}
else:
    require(HID_ES_ABI_PATH.is_file(), f'Missing IOHIDEventService ABI fixture: {HID_ES_ABI_PATH}')
    hid_es_abi = json.loads(HID_ES_ABI_PATH.read_text())
    require(hid_es_abi['kernelcache_sha256'] == abi['kernelcache_sha256'],
            'IOHIDEventService ABI fixture kernelcache SHA mismatch')
    hid_es_slots = [(int(t, 16), int(d, 16)) for t, d in hid_es_abi['slots']]
    hid_es_pure = {i for i, (t, _) in enumerate(hid_es_slots) if t == PURE_TARGET}

    accel_svc_obj = OUT / 'wuji_accel_service.o'
    compile_cpp(SCRIPTS_DIR / 'wuji_accel_service.cpp', accel_svc_obj,
                extra=('-I', str(iohid_inc), '-idirafter', str(mac_kern_hdrs)))
    accel_svc_raw = accel_svc_obj.read_bytes()
    accel_svc_syms = object_symbols(accel_svc_raw)
    hid_es_bindings = {n: int(v, 16) + slide for n, v in hid_es_abi['bindings'].items()}

    es_by_div = {}
    for i, (_, d) in enumerate(hid_es_slots):
        es_by_div.setdefault(d, []).append(i)
    es_slot_of = {}
    for es_vt in ('__ZTV16WujiAccelService', '__ZTV15WujiGyroService', '__ZTV22WujiOrientationService'):
        es_entries = object_vtable(accel_svc_raw, accel_svc_syms, es_vt, len(hid_es_slots))
        require(all(es_entries), f'{es_vt}: expected {len(hid_es_slots)} IOHIDEventService slots')
        for i, (ename, word) in enumerate(es_entries):
            require((word >> 63) and ((word >> 48) & 1) and ((word >> 49) & 3 == 0) and
                    (((word >> 32) & 0xffff) == hid_es_slots[i][1]),
                    f'{es_vt} slot {i} ({ename}) PAC diversity mismatch (want {hid_es_slots[i][1]:#x})')
            if '17IOHIDEventService' in ename:
                es_slot_of[ename] = i

    for name in sorted({n for n, _, k in accel_svc_syms if k == 1 and
                        ('17IOHIDEventService' in n or '10IOHIDEvent' in n)} - set(hid_es_bindings)):
        slot = es_slot_of[name] if name in es_slot_of else es_by_div[discriminator(name[1:])][0]
        require(slot not in hid_es_pure, f'{name}: not an abstract original slot')
        hid_es_bindings[name] = hid_es_slots[slot][0] + slide

    hid_es_data_syms = {
        '__ZN17IOHIDEventService10gMetaClassE', '__ZTV17IOHIDEventService',
        '__ZN10IOHIDEvent10gMetaClassE', '__ZTV10IOHIDEvent',
    }
    hid_es_bind_objs = emit_pac_bindings('hid-es', hid_es_bindings, hid_es_data_syms, sdk)
    accel_svc_late = OUT / 'wuji_accel_service.late.o'
    run([llvm / 'llvm-objcopy', '--remove-section=__DATA,__mod_init_func',
         '--globalize-symbol=__GLOBAL__sub_I_wuji_accel_service.cpp',
         accel_svc_obj, accel_svc_late])
    board_objs += [accel_svc_late, *hid_es_bind_objs]
    print(f'HID EventService: {len(hid_es_bindings)} original bindings, WujiAccelService+WujiGyroService+WujiOrientationService match all {len(hid_es_slots)} PAC diversities')

# ==============================================================================
# 5. Adreno 840v2 Kernel Driver + 24A446 IOAcceleratorES PAC ABI
# ==============================================================================
a840_dir = find_up('scripts/adreno840')
gpu_out = OUT / 'adreno840'
gpu_out.mkdir(exist_ok=True)
pm4_kit = ROOT / 'kits/AdrenoPM4'
smmu_kit = ROOT / 'kits/ArmSmmu4K'
gpu_inc = ('-I', str(a840_dir), '-I', str(a840_dir / 'platform/sm8750'),
           '-I', str(pm4_kit), '-I', str(smmu_kit), '-I', str(ROOT / 'drivers/GopFramebuffer'),
           '-DWUJI_ENABLE_S9_METAL=1', *(('-DXNU_TARGET_OS_OSX=1',) if MACOS else ()))

# Detect real pinned Adreno 840v2 firmware blobs (present on local/private builds; absent on public CI).
fw_root = Path(os.environ.get('UNIXNU_DEVICE') or SCRIPTS_DIR.parent) / '.cache/firmware/wuji-gpu'
fw_pins = [
    ('gen80200_gmu.bin', 'native_adreno_firmware_image',     114231, '259c6a9f3b59333da4d99a966dc313853b571989b35022464ceb38e9aaef4e8c'),
    ('gen80200_sqe.fw',  'native_adreno_sqe_firmware_image', 121172, '1f1c7bae8050a9910902ec42b3d741ff3a68bc21114dea966a502ade2a9b606d'),
    ('gen80200_aqe.fw',  'native_adreno_aqe_firmware_image',  25880, 'ed7916ca84e663d63fa94b0d40cc8c222e362e6cff860c539a8cca30d3721b68'),
    ('gen80200_zap.mbn', 'native_adreno_zap_image',           12288, '218140bf234184d45a03558793c863b5d66dde7a6c20d0d0d3c067d8ab8e425b'),
]
has_real_gpu_fw = all((fw_root / fname).is_file() for fname, _, _, _ in fw_pins)

accel_late = None
for cpp in sorted(a840_dir.glob('*.cpp')) + [SCRIPTS_DIR / 'wuji_gpu_board.cpp']:
    if cpp.name == 'NativeAdrenoFirmwareDefaults.cpp' and has_real_gpu_fw:
        continue
    dst = gpu_out / (cpp.stem + '.o')
    compile_cpp(cpp, dst, extra=gpu_inc, size_opt=(cpp.name not in {'NativeAdrenoSubmit.cpp', 'NativeAdrenoRing.cpp', 'NativeAdrenoUserClient.cpp', 'A830Dcvs.cpp'}))
    if cpp.name == 'NativeAdrenoAccelerator.cpp':
        accel_late = gpu_out / 'NativeAdrenoAccelerator.late.o'
        run([llvm / 'llvm-objcopy', '--remove-section=__DATA,__mod_init_func',
             '--globalize-symbol=__GLOBAL__sub_I_NativeAdrenoAccelerator.cpp', dst, accel_late])
        board_objs.append(accel_late)
    else:
        board_objs.append(dst)

for csrc in sorted((a840_dir / 'platform/sm8750').glob('*.c')) + [pm4_kit / 'AdrenoPM4.c'] + sorted(smmu_kit.glob('ArmSmmu4K*.c')):
    dst = gpu_out / (csrc.stem + '.o')
    compile_c(csrc, dst, extra=gpu_inc, size_opt=(csrc.name != 'AdrenoPM4.c'))
    board_objs.append(dst)

# Bind IOAcceleratorES against upstream scripts/data/ioaccelerator-base-abi-24A446.json
accel_plan = json.loads(ACCEL_ABI_PATH.read_text())
accel_slide = int(accel_plan['collection_slide'], 16)
accel_cls = '13IOAccelerator' if MACOS else '15IOAcceleratorES'
accel_bindings = {
    f'__ZN{accel_cls}C2EPK11OSMetaClass': int(accel_plan['protected_compatible_constructor_aliases'][0], 16) + accel_slide,
    f'__ZN{accel_cls}D2Ev': int(accel_plan['nondeleting_destructor'], 16) + accel_slide,
    f'__ZN{accel_cls}10gMetaClassE': int(accel_plan['metaclass'], 16) + accel_slide,
}
board_objs += emit_pac_bindings('accel', accel_bindings, {f'__ZN{accel_cls}10gMetaClassE'}, sdk)

# Embed real pinned Adreno 840v2 firmware blobs under native_adreno_*_image/_size (page-aligned, SHA-256 verified)
if has_real_gpu_fw:
    fw_asm_lines = ['.section __DATA,__firmware' if MACOS else '.section __DATA,__const']
    for fname, sym, exp_len, exp_sha in fw_pins:
        fp = fw_root / fname
        raw_fw = fp.read_bytes()
        require(len(raw_fw) == exp_len and hashlib.sha256(raw_fw).hexdigest() == exp_sha,
                f'GPU firmware digest mismatch for {fp}: got len={len(raw_fw)} sha={hashlib.sha256(raw_fw).hexdigest()}')
        lbl = '_' + sym
        fw_asm_lines += [
            '.p2align 12', f'.globl {lbl}', f'{lbl}:',
            f'.incbin {json.dumps(str(fp.resolve()))}',
            f'{lbl}_end:', '.p2align 3', f'.globl {lbl}_size', f'{lbl}_size:', f'.quad {lbl}_end-{lbl}',
        ]
    fw_asm = gpu_out / 'wuji_gpu_firmware.S'
    fw_asm.write_text('\n'.join(fw_asm_lines) + '\n')
    fw_obj = gpu_out / 'wuji_gpu_firmware.o'
    run(['xcrun', 'clang', '-target', TRIPLE, '-isysroot', sdk, '-c', fw_asm, '-o', fw_obj])
    board_objs.append(fw_obj)


# ==============================================================================
# 5b. NativeRamBlock + IOBlockStorageDevice (24A446 Data DBRDISK1 + Persist)
# ==============================================================================
storage_hdrs = ROOT / 'build/storage-abi/include'
storage_src_dir = ROOT / 'refer/IOStorageFamily'
ram_block_dir = next((p / 'drivers/RamBlock' for p in (ROOT, *ROOT.parents[:6])
                      if (p / 'drivers/RamBlock/NativeRamBlock.cpp').is_file()), None)
if ram_block_dir is None:
    ux_root = next((p for p in (ROOT, *ROOT.parents[:6]) if (p / '.gitmodules').is_file()), None)
    require(ux_root is not None, 'Unable to locate upstream UniXNU root for drivers/RamBlock')
    run(['git', '-C', str(ux_root), 'submodule', 'update', '--init', '--depth', '1', 'drivers/RamBlock'])
    ram_block_dir = ux_root / 'drivers/RamBlock'
require((ram_block_dir / 'NativeRamBlock.cpp').is_file(), f'Missing NativeRamBlock.cpp in {ram_block_dir}')
ram_out = OUT / 'ram-block'
ram_out.mkdir(exist_ok=True)
ram_inc = ('-I', str(storage_hdrs), '-I', str(ram_block_dir))
if MACOS:
    osx_hdr = ram_out / 'macos-target.h'
    osx_hdr.write_text('/* Generated: the macOS IOStorageFamily ABI on the iOS-triple kernel. */\n'
                       '#include <TargetConditionals.h>\n#undef TARGET_OS_OSX\n#define TARGET_OS_OSX 1\n')
    ram_inc = (*ram_inc, '-include', str(osx_hdr))

iobd_orig = (storage_src_dir / 'IOBlockStorageDevice.cpp').read_text()
iobd_macro = 'OSDefineMetaClassAndAbstractStructors(IOBlockStorageDevice,IOService)'
require(iobd_orig.count(iobd_macro) == 1, 'IOBlockStorageDevice macro anchor missing')
iobd_src = ram_out / 'IOBlockStorageDevice.cpp'
iobd_src.write_text(iobd_orig.replace(iobd_macro, """
extern "C" const OSMetaClass *native_source_storage_parent(void);
OSDefineMetaClassWithInit(IOBlockStorageDevice, IOService, )
IOBlockStorageDevice::MetaClass::MetaClass()
    : OSMetaClass("UniXNUBlockStorageDevice", native_source_storage_parent(), sizeof(IOBlockStorageDevice)) {}
OSDefineAbstractStructors(IOBlockStorageDevice, IOService)
OSDefineOperatorMethods(IOBlockStorageDevice)
"""))
iobd_obj = ram_out / 'IOBlockStorageDevice.o'
compile_cpp(iobd_src, iobd_obj, extra=(*ram_inc, '-Wno-error'))
iobd_late = ram_out / 'IOBlockStorageDevice.late.o'
run([llvm / 'llvm-objcopy', '--remove-section=__DATA,__mod_init_func',
     '--globalize-symbol=__GLOBAL__sub_I_IOBlockStorageDevice.cpp', iobd_obj, iobd_late])
board_objs.append(iobd_late)

ram_orig = (ram_block_dir / 'NativeRamBlock.cpp').read_text()
# Remove weak_import so ld64 links strong local symbols without chained imports.
ram_patched = ram_orig.replace(' __attribute__((weak_import))', '')
old_select_guard = '  if (!uuid || strlen(uuid) != 36 || !device || !path || size < 6) return 0;'
new_select_guard = (
    '  const bool wildcard = uuid && strcmp(uuid, "*") == 0;\n'
    '  if (!uuid || (!wildcard && strlen(uuid) != 36) || !device || !path || size < 6) return 0;'
)
old_select_match = (
    '  OSDictionary *matching = IOService::serviceMatching("IOMedia");\n'
    '  OSDictionary *properties = OSDictionary::withCapacity(1);\n'
    '  OSString *wanted = OSString::withCString(uuid);\n'
    '  if (!matching || !properties || !wanted) {\n'
    '    OSSafeReleaseNULL(wanted); OSSafeReleaseNULL(properties); OSSafeReleaseNULL(matching);\n'
    '    return 0;\n'
    '  }\n'
    '  bool ready = properties->setObject("UUID", wanted) && matching->setObject("IOPropertyMatch", properties);\n'
    '  wanted->release(); properties->release();'
)
new_select_match = (
    '  for (unsigned attempt = 0; attempt < 300; ++attempt) {\n'
    '  OSDictionary *matching = IOService::serviceMatching("IOMedia");\n'
    '  OSDictionary *properties = wildcard ? nullptr : OSDictionary::withCapacity(1);\n'
    '  OSString *wanted = wildcard ? nullptr : OSString::withCString(uuid);\n'
    '  if (!matching || (!wildcard && (!properties || !wanted))) {\n'
    '    OSSafeReleaseNULL(wanted); OSSafeReleaseNULL(properties); OSSafeReleaseNULL(matching);\n'
    '    return 0;\n'
    '  }\n'
    '  bool ready = wildcard ? true : (properties->setObject("UUID", wanted) && matching->setObject("IOPropertyMatch", properties));\n'
    '  OSSafeReleaseNULL(wanted); OSSafeReleaseNULL(properties);'
)
old_select_cmp = (
    '    if (!identity || strcmp(identity->getCStringNoCopy(), uuid) || !name || !mjr || !mnr ||'
)
new_select_cmp = (
    '    OSBoolean *whole = OSDynamicCast(OSBoolean, media->getProperty("Whole"));\n'
    '    const bool wantMatch = wildcard\n'
    '        ? (whole != kOSBooleanTrue && identity && identity->getLength() == 36 &&\n'
    '           media->getName() && strcmp(media->getName(), "Data") == 0)\n'
    '        : (identity && strcmp(identity->getCStringNoCopy(), uuid) == 0);\n'
    '    if (!wantMatch || !name || !mjr || !mnr ||'
)
old_select_end = (
    '  iterator->release();\n'
    '  if (!selected || matches != 1) return 0;'
)
new_select_end = (
    '  iterator->release();\n'
    '  if (selected && (matches == 1 || wildcard)) {\n'
    '    *device = candidate;\n'
    '    strlcpy(path, candidatePath, size);\n'
    '    if (seedBase) *seedBase = base;\n'
    '    if (seedBytes) *seedBytes = bytes;\n'
    '    if (seedDigest) memcpy(seedDigest, hash, 32);\n'
    '    return 1;\n'
    '  }\n'
    '  if (!native_ram_block_ready || matches > 0) return 0;\n'
    '  IOSleep(10);\n'
    '  }\n'
    '  return 0;\n'
    '  if (false) {'
)
# Cleaner rewrite: avoid dead `if (false) {` by matching up to `return 1;\n}`
old_select_tail = (
    '  iterator->release();\n'
    '  if (!selected || matches != 1) return 0;\n'
    '  *device = candidate;\n'
    '  strlcpy(path, candidatePath, size);\n'
    '  if(seedBase)*seedBase=base;\n'
    '  if(seedBytes)*seedBytes=bytes;\n'
    '  if(seedDigest)memcpy(seedDigest,hash,32);\n'
    '  return 1;\n'
    '}'
)
new_select_tail = (
    '  iterator->release();\n'
    '  if (selected && matches == 1) {\n'
    '    *device = candidate;\n'
    '    strlcpy(path, candidatePath, size);\n'
    '    if (seedBase) *seedBase = base;\n'
    '    if (seedBytes) *seedBytes = bytes;\n'
    '    if (seedDigest) memcpy(seedDigest, hash, 32);\n'
    '    return 1;\n'
    '  }\n'
    '  if (!native_ram_block_ready) break;\n'
    '  IOSleep(10);\n'
    '  }\n'
    '  return 0;\n'
    '}'
)
# Also in wildcard mode allow scanning multiple IOMedia nodes (container whole-disk + Data leaf)
old_loop_cnt = '    if (++matches != 1) { selected = false; break; }'
new_loop_cnt = '    if (!wildcard && ++matches != 1) { selected = false; break; }'
old_loop_pick = '      selected = true;\n      break;'
new_loop_pick = '      if (wildcard && ++matches != 1) { selected = false; break; }\n      selected = true;\n      break;'

for pat in (old_select_guard, old_select_match, old_select_cmp, old_select_tail, old_loop_cnt, old_loop_pick):
    require(ram_patched.count(pat) == 1, f'NativeRamBlock patch anchor missing: {pat[:60]}')
ram_patched = (ram_patched
               .replace(old_select_guard, new_select_guard, 1)
               .replace(old_select_match, new_select_match, 1)
               .replace(old_select_cmp, new_select_cmp, 1)
               .replace(old_loop_cnt, new_loop_cnt, 1)
               .replace(old_loop_pick, new_loop_pick, 1)
               .replace(old_select_tail, new_select_tail, 1))
ram_src = ram_out / 'NativeRamBlock.cpp'
ram_src.write_text(ram_patched)
ram_obj = ram_out / 'NativeRamBlock.o'
compile_cpp(ram_src, ram_obj, extra=(*ram_inc, '-Wno-error'))
ram_late = ram_out / 'NativeRamBlock.late.o'
run([llvm / 'llvm-objcopy', '--remove-section=__DATA,__mod_init_func',
     '--globalize-symbol=__GLOBAL__sub_I_NativeRamBlock.cpp', ram_obj, ram_late])
board_objs.append(ram_late)

ram_sup_obj = ram_out / 'wuji_ram_block_support.o'
compile_cpp(SCRIPTS_DIR / 'wuji_ram_block_support.cpp', ram_sup_obj, extra=ram_inc)
board_objs.append(ram_sup_obj)

ufs_blk_obj = ram_out / 'wuji_ufs_block.o'
compile_cpp(SCRIPTS_DIR / 'wuji_ufs_block.cpp', ufs_blk_obj, extra=ram_inc)
ufs_blk_late = ram_out / 'wuji_ufs_block.late.o'
run([llvm / 'llvm-objcopy', '--remove-section=__DATA,__mod_init_func',
     '--globalize-symbol=__GLOBAL__sub_I_wuji_ufs_block.cpp', ufs_blk_obj, ufs_blk_late])
board_objs.append(ufs_blk_late)


# ==============================================================================
# 5c. Native AppleUSBXDCI (SM8850 QcomDwc3Xdci + 24A446 arm64e PAC ABI)
# ==============================================================================
USB_ABI_PATH = SCRIPTS_DIR / f'usb-xdci-{BUILD}.json'
require(USB_ABI_PATH.is_file(), f'Missing AppleUSBXDCI ABI fixture: {USB_ABI_PATH}')
usb_abi = json.loads(USB_ABI_PATH.read_text())
require(usb_abi['kernelcache_sha256'] == abi['kernelcache_sha256'], 'USB XDCI fixture kernelcache SHA mismatch')
usb_slots = [(int(t, 16), int(d, 16)) for t, d in usb_abi['slots']]
usb_methods = {int(k): v for k, v in usb_abi['methods'].items()}
usb_pure = {i for i, (t, _) in enumerate(usb_slots) if t == PURE_TARGET}
usb_out = OUT / 'wuji-usb-xdci'
usb_out.mkdir(parents=True, exist_ok=True)
usb_names = ({int(k): v for k, v in usb_abi['macros'].items()} if 'macros' in usb_abi else
             {179: 'XDCI_KEEP_CONFIGURATIONS', 227: 'XDCI_DESIRED_POWER', 267: 'XDCI_TRANSPORT_ACTIVE', 268: 'XDCI_POWER_ON',
              269: 'XDCI_POWER_OFF', 270: 'XDCI_PARAMETERS', 275: 'XDCI_CONTROLLER_RESET', 277: 'XDCI_PERIODIC_USAGE',
              278: 'XDCI_PERIODIC_SET'})
usb_header = '''// Generated from the reviewed 24A446 AppleUSBXDCI fixture; opaque private storage only.
#pragma once
#include <IOKit/IOService.h>
'''
for slot, macro in usb_names.items():
    usb_header += f'#define {macro} {usb_methods[slot]["name"]}\n'
usb_header += f'''class AppleUSBXDCI : public IOService {{
 OSDeclareAbstractStructors(AppleUSBXDCI)
 unsigned char originalPrivate[{usb_abi['instance_size']}-sizeof(IOService)];
public:
 void free() override;
 bool init(OSDictionary *properties=nullptr) override;
 IOReturn setProperties(OSObject *) override;
 bool start(IOService *) override;
 void stop(IOService *) override;
 bool terminate(IOOptionBits options=0) override;
 IOWorkLoop *getWorkLoop() const override;
 IOReturn callPlatformFunction(const OSSymbol *,bool,void *,void *,void *,void *) override;
 IOReturn setPowerState(unsigned long,IOService *) override;
 unsigned long maxCapabilityForDomainState(IOPMPowerFlags) override;
 unsigned long initialPowerStateForDomainState(IOPMPowerFlags) override;
 IOReturn powerStateWillChangeTo(IOPMPowerFlags,unsigned long,IOService *) override;
 IOReturn powerStateDidChangeTo(IOPMPowerFlags,unsigned long,IOService *) override;
'''
for i in range(usb_abi.get('base_slots', 168), len(usb_slots)):
    m = usb_methods[i]
    suffix = '=0' if i in usb_pure else ''
    usb_header += f' virtual {m["returns"]} {m["name"]}({m["parameters"]}){suffix};\n'
usb_header += f'}};\nstatic_assert(sizeof(AppleUSBXDCI)=={usb_abi["instance_size"]},"Original AppleUSBXDCI instance size");\n'
(usb_out / 'OriginalUsbXdciABI.h').write_text(usb_header)

usb_flags = ('-I', str(usb_out), '-I', str(SCRIPTS_DIR))
usb_xdci_obj = usb_out / 'wuji_usb_xdci.o'
usb_probe_obj = usb_out / 'wuji_usb_xdci_probe.o'
compile_cpp(SCRIPTS_DIR / 'wuji_usb_xdci.cpp', usb_xdci_obj, extra=usb_flags)
compile_cpp(SCRIPTS_DIR / 'wuji_usb_xdci_probe.cpp', usb_probe_obj, extra=usb_flags)

usb_raw = usb_xdci_obj.read_bytes()
usb_found = object_symbols(usb_raw)
usb_bindings = {n: int(v, 16) + slide for n, v in usb_abi['bindings'].items()}
usb_vt = '__ZTV12QcomDwc3Xdci'
usb_entries = object_vtable(usb_raw, usb_found, usb_vt, len(usb_slots))
require(all(usb_entries), f'{usb_vt}: expected {len(usb_slots)} AppleUSBXDCI entries')
for i, (name, word) in enumerate(usb_entries):
    require(word >> 63 and (word >> 48) & 1 and (word >> 49) & 3 == 0 and ((word >> 32) & 0xffff) == usb_slots[i][1],
            f'{usb_vt} slot {i} ({name}) PAC diversity mismatch (want {usb_slots[i][1]:#x})')
    if '12AppleUSBXDCI' in name:
        require(i not in usb_pure, f'{usb_vt} slot {i} ({name}) implements an abstract original slot')
        require(usb_bindings.setdefault(name, usb_slots[i][0] + slide) == usb_slots[i][0] + slide, f'{name}: one original address')
    elif not name.startswith(('__ZN12QcomDwc3Xdci', '__ZNK12QcomDwc3Xdci')):
        require(i < usb_abi.get('base_slots', 168), f'{usb_vt} slot {i} ({name}) not inherited from IOService')
usb_slot_by_div = {d: i for i, (_, d) in enumerate(usb_slots)}
for name in sorted({n for n, _, k in usb_found if k == 1 and '12AppleUSBXDCI' in n} - set(usb_bindings)):
    slot = usb_slot_by_div.get(discriminator(name[1:]))
    require(slot is not None and slot not in usb_pure, f'{name}: unresolved AppleUSBXDCI concrete slot')
    usb_bindings[name] = usb_slots[slot][0] + slide

usb_bind_objs = emit_pac_bindings(
    'usb', usb_bindings,
    {'__ZN12AppleUSBXDCI10gMetaClassE', '__ZTV12AppleUSBXDCI'}, sdk
)
usb_xdci_late = usb_out / 'wuji_usb_xdci.late.o'
run([llvm / 'llvm-objcopy', '--remove-section=__DATA,__mod_init_func',
     '--globalize-symbol=__GLOBAL__sub_I_wuji_usb_xdci.cpp', usb_xdci_obj, usb_xdci_late])
board_objs += [usb_xdci_late, *usb_bind_objs, usb_probe_obj]
print(f'USB XDCI: {len(usb_bindings)} original bindings, {usb_vt} matches all {len(usb_slots)} PAC diversities')

# ==============================================================================
# 5d. SoftwareAES (NativeAES.cpp + 24A446 IOAESAccelerator arm64e PAC ABI)
# ==============================================================================
require(AES_ABI_PATH.is_file(), f'Missing SoftwareAES ABI fixture: {AES_ABI_PATH}')
aes_abi = json.loads(AES_ABI_PATH.read_text())
require(aes_abi['kernelcache_sha256'] == abi['kernelcache_sha256'], 'SoftwareAES fixture kernelcache SHA mismatch')
require(aes_abi.get('collection_slide') == abi['collection_slide'], 'SoftwareAES fixture collection_slide mismatch')
require(int(aes_abi['instance_size'], 16) == 0x120, 'IOAESAccelerator instance size must be 0x120 (OriginalAESABI.h)')
aes_base = aes_abi.get('base_slots', BASE)
require(aes_base == BASE, f'SoftwareAES base_slots mismatch: {aes_base} != {BASE}')
aes_slots = [(int(t, 16), int(d, 16)) for t, d in aes_abi['slots']]
aes_pure = int(aes_abi['pure_target'], 16)
aes_out = OUT / 'software-aes'
aes_out.mkdir(parents=True, exist_ok=True)
aes_src = ROOT / 'drivers/SoftwareAES/NativeAES.cpp'
require(aes_src.is_file(), f'Missing SoftwareAES source: {aes_src}')
aes_obj = aes_out / 'NativeAES.o'
compile_cpp(aes_src, aes_obj, extra=('-DNATIVE_AES_DARWIN26=1', '-I', str(aes_src.parent)))

aes_raw = aes_obj.read_bytes()
aes_found = object_symbols(aes_raw)
aes_bindings = {n: int(v, 16) + slide for n, v in aes_abi['bindings'].items()}
aes_vt = '__ZTV9NativeAES'
aes_family = ('19IOCryptoAccelerator', '16IOAESAccelerator')
aes_own = ('__ZN9NativeAES', '__ZNK9NativeAES')
aes_entries = object_vtable(aes_raw, aes_found, aes_vt, len(aes_slots) + 1)
require(all(aes_entries[:len(aes_slots)]) and not aes_entries[len(aes_slots)],
        f'{aes_vt}: expected exactly {len(aes_slots)} IOAESAccelerator entries')
for i, (name, word) in enumerate(aes_entries[:len(aes_slots)]):
    require(word >> 63 and (word >> 48) & 1 and (word >> 49) & 3 == 0 and ((word >> 32) & 0xffff) == aes_slots[i][1],
            f'{aes_vt} slot {i} ({name}) PAC diversity mismatch (want {aes_slots[i][1]:#x})')
    if name.startswith(aes_own):
        continue
    if any(c in name for c in aes_family):
        require(aes_slots[i][0] != aes_pure, f'{aes_vt} slot {i} ({name}) inherits an abstract original slot')
        require(aes_bindings.setdefault(name, aes_slots[i][0] + slide) == aes_slots[i][0] + slide,
                f'{aes_vt} slot {i} ({name}): address mismatch against fixture')
    else:
        require(i < aes_base, f'{aes_vt} slot {i} ({name}) not inherited within IOService base slots')

aes_used = {n for n, _, k in aes_found if k == 1 and any(c in n for c in aes_family)}
require(not (aes_used - set(aes_bindings)), f'SoftwareAES unresolved imports: {sorted(aes_used - set(aes_bindings))}')
aes_used |= {e[0] for e in aes_entries[:len(aes_slots)] if not e[0].startswith(aes_own) and any(c in e[0] for c in aes_family)}
aes_bind_objs = emit_pac_bindings(
    'aes',
    {n: aes_bindings[n] for n in aes_used},
    {n for n in aes_used if n.endswith('10gMetaClassE') or n.startswith('__ZTV')},
    sdk,
)
aes_late = aes_out / 'NativeAES.late.o'
run([llvm / 'llvm-objcopy', '--remove-section=__DATA,__mod_init_func',
     '--globalize-symbol=__GLOBAL__sub_I_NativeAES.cpp', aes_obj, aes_late])
aes_probe_obj = aes_out / 'wuji_software_aes_probe.o'
compile_cpp(SCRIPTS_DIR / 'wuji_software_aes_probe.cpp', aes_probe_obj)
board_objs += [aes_late, *aes_bind_objs, aes_probe_obj]
print(f'SoftwareAES: {len(aes_used)} original bindings, {aes_vt} matches all {len(aes_slots)} PAC diversities')

# ==============================================================================
# 5d-mac. WujiEthernet en0 (macOS IONetworkingFamily IOEthernetController ABI)
# ==============================================================================
if MACOS:
    require(ETH_ABI_PATH.is_file(), f'Missing Ethernet ABI fixture: {ETH_ABI_PATH}')
    eth_abi = json.loads(ETH_ABI_PATH.read_text())
    require(eth_abi['kernelcache_sha256'] == abi['kernelcache_sha256'], 'Ethernet fixture kernelcache SHA mismatch')
    require(eth_abi.get('collection_slide') == abi['collection_slide'], 'Ethernet fixture collection_slide mismatch')
    eth_base = eth_abi.get('base_slots', BASE)
    eth_out = OUT / 'ethernet'
    eth_out.mkdir(parents=True, exist_ok=True)
    # Apple published IONetworkingFamily-188 headers declare IONetworkController reserved slots 2-5 under __PRIVATE_SPI__.
    ionet = ROOT / '.cache/IONetworkingFamily-188'
    if not (ionet / 'IONetworkController.h').is_file():
        ionet.parent.mkdir(parents=True, exist_ok=True)
        run(['git', 'clone', '-q', '--depth', '1', '--branch', 'IONetworkingFamily-188',
             'https://github.com/apple-oss-distributions/IONetworkingFamily.git', str(ionet)], timeout=180)
    ionet_inc = eth_out / 'include/IOKit'
    ionet_inc.mkdir(parents=True, exist_ok=True)
    net_link = ionet_inc / 'network'
    if net_link.is_symlink() or net_link.exists():
        net_link.unlink()
    net_link.symlink_to(ionet.resolve())
    eth_obj = eth_out / 'wuji_ethernet.o'
    compile_cpp(SCRIPTS_DIR / 'wuji_ethernet.cpp', eth_obj, extra=(
        '-I', str(eth_out / 'include'),
        '-idirafter', str(mac_kern_hdrs),
        f'-DWUJI_ETHERNET_CONTROLLER_SIZE={eth_abi["instance_size"]}',
        f'-DWUJI_ETHERNET_INTERFACE_SIZE={eth_abi["interface_instance_size"]}',
    ))
    eth_raw = eth_obj.read_bytes()
    eth_found = object_symbols(eth_raw)
    eth_pure = int(eth_abi['pure_target'], 16)
    eth_bindings = {n: int(v, 16) + slide for n, v in eth_abi['bindings'].items()}
    eth_family = tuple(f'{len(c)}{c}' for c in (
        'IONetworkController', 'IOEthernetController', 'IONetworkMedium',
        'IONetworkInterface', 'IOEthernetInterface', 'IOOutputQueue',
    ))
    eth_used = {n for n, _, k in eth_found if k == 1 and any(c in n for c in eth_family)}

    def eth_check_vtable(cls, base, base_slots):
        vt = f'__ZTV{len(cls)}{cls}'
        own = (f'__ZN{len(cls)}{cls}', f'__ZNK{len(cls)}{cls}')
        entries = object_vtable(eth_raw, eth_found, vt, len(base_slots) + 1)
        require(all(entries[:len(base_slots)]) and not entries[len(base_slots)],
                f'{vt}: expected exactly {len(base_slots)} {base} entries')
        override_slot = {}
        for i, (name, word) in enumerate(entries[:len(base_slots)]):
            require(word >> 63 and (word >> 48) & 1 and (word >> 49) & 3 == 0 and ((word >> 32) & 0xffff) == base_slots[i][1],
                    f'{vt} slot {i} ({name}) PAC diversity mismatch (want {base_slots[i][1]:#x})')
            if name.startswith(own):
                pfx = own[0] if name.startswith(own[0]) else own[1]
                override_slot[name[len(pfx):]] = i
            elif any(c in name for c in eth_family):
                require(base_slots[i][0] != eth_pure, f'{vt} slot {i} ({name}) inherits an abstract original slot')
                require(eth_bindings.setdefault(name, base_slots[i][0] + slide) == base_slots[i][0] + slide,
                        f'{vt} slot {i} ({name}): address mismatch against fixture')
            else:
                require(i < eth_base, f'{vt} slot {i} ({name}) not inherited within IOService base slots')
        for name in sorted(eth_used - set(eth_bindings)):
            tail = next((name[len(q):] for q in (f'__ZN{len(base)}{base}', f'__ZNK{len(base)}{base}') if name.startswith(q)), None)
            if tail in override_slot:
                eth_bindings[name] = base_slots[override_slot[tail]][0] + slide
        eth_used.update(e[0] for e in entries[:len(base_slots)] if not e[0].startswith(own) and any(c in e[0] for c in eth_family))
        return vt

    eth_slots = [(int(t, 16), int(d, 16)) for t, d in eth_abi['slots']]
    eth_if_slots = [(int(t, 16), int(d, 16)) for t, d in eth_abi['interface_slots']]
    eth_vt = eth_check_vtable('WujiEthernet', 'IOEthernetController', eth_slots)
    eth_if_vt = eth_check_vtable('WujiEthernetInterface', 'IOEthernetInterface', eth_if_slots)
    require(not (eth_used - set(eth_bindings)), f'Ethernet unresolved imports: {sorted(eth_used - set(eth_bindings))}')
    eth_bind_objs = emit_pac_bindings(
        'eth',
        {n: eth_bindings[n] for n in eth_used},
        {n for n in eth_used if n.endswith('10gMetaClassE') or n.startswith('__ZTV')},
        sdk,
    )
    eth_late = eth_out / 'wuji_ethernet.late.o'
    run([llvm / 'llvm-objcopy', '--remove-section=__DATA,__mod_init_func',
         '--globalize-symbol=__GLOBAL__sub_I_wuji_ethernet.cpp', eth_obj, eth_late])
    board_objs += [eth_late, *eth_bind_objs]
    print(f'Ethernet: {len(eth_used)} original bindings, {eth_vt} matches {len(eth_slots)} slots, {eth_if_vt} matches {len(eth_if_slots)} slots')

# ==============================================================================
# 5e. ArmCpu 3c6a409 (Retarget Peripheral SPIs off CPU0 to Online P-cores)
# ==============================================================================
armcpu_dir = ROOT / 'drivers/ArmCpu'
armcpu_orig = armcpu_dir / 'ArmCpu.cpp'
if armcpu_orig.is_file():
    armcpu_text = armcpu_orig.read_text()
    if 'retargetSpisAfterSmp' not in armcpu_text:
        armcpu_patches = [
            (
                'struct ArmCpuSpi {uint32_t id; void (*handler) (void *); void *context; volatile uint64_t count;};\n'
                'static ArmCpuSpi gSpi[ARMCPU_SPI_SLOTS];\n'
                'static uint32_t gSpiRoutes[1024];\n'
                'static volatile uint32_t gSpiUsed = 0;\n'
                'static uint64_t gBootAffinity = 0;\n'
                'static IOLock *gSpiRegistrationLock;',
                'struct ArmCpuSpi {uint32_t id; void (*handler) (void *); void *context; volatile uint64_t count; uint64_t targetAffinity;};\n'
                'static ArmCpuSpi gSpi[ARMCPU_SPI_SLOTS];\n'
                'static uint32_t gSpiRoutes[1024];\n'
                'static volatile uint32_t gSpiUsed = 0;\n'
                'static uint64_t gBootAffinity = 0;\n'
                'static uint32_t gBootLogicalId = 0;\n'
                'static uint64_t gCoreAffinity[ARMCPU_SMP_SLOTS];\n'
                'static uint8_t gCoreClusterType[ARMCPU_SMP_SLOTS];\n'
                'static volatile uint32_t gCoreOnlineMask = 0;\n'
                'static uint32_t gExpectedOnlineMask = 0;\n'
                'static int32_t gSpiCpuArg = 0;\n'
                'static int32_t gSpiPinArg = 1;\n'
                'static volatile uint32_t gSmpSpiReady = 0;\n'
                'static volatile uint32_t gSpiSleepPendingRestore = 0;\n'
                'static uint32_t gSpiRrCursor = 0;\n'
                'static IOLock *gSpiRegistrationLock;\n'
                'extern "C" {\n'
                'volatile uint32_t armcpu_spi_target_mask = 0;\n'
                'volatile uint32_t armcpu_spi_retargeted = 0;\n'
                '}\n'
                'static uint64_t spiSelectAffinity (uint32_t rrIndex, uint32_t *targetMaskOut)\n'
                '{\n'
                '  const uint32_t online = __atomic_load_n (&gCoreOnlineMask, __ATOMIC_ACQUIRE);\n'
                '  if (gSpiCpuArg == 0 || __atomic_load_n (&gSmpSpiReady, __ATOMIC_ACQUIRE) == 0) {\n'
                '    if (targetMaskOut != nullptr) { *targetMaskOut = 1U << (gBootLogicalId & 7); }\n'
                '    return gBootAffinity;\n'
                '  }\n'
                '  if (gSpiCpuArg > 0 && gSpiCpuArg < ARMCPU_SMP_SLOTS) {\n'
                '    const uint32_t c = static_cast<uint32_t> (gSpiCpuArg);\n'
                '    if ((online & (1U << c)) != 0) {\n'
                '      if (targetMaskOut != nullptr) { *targetMaskOut = 1U << c; }\n'
                '      return gCoreAffinity[c];\n'
                '    }\n'
                '    if (targetMaskOut != nullptr) { *targetMaskOut = 1U << (gBootLogicalId & 7); }\n'
                '    return gBootAffinity;\n'
                '  }\n'
                '  uint32_t targets[ARMCPU_SMP_SLOTS];\n'
                '  unsigned count = 0;\n'
                '  for (uint32_t c = 0; c < ARMCPU_SMP_SLOTS; c++) {\n'
                '    if (c == gBootLogicalId || (online & (1U << c)) == 0) { continue; }\n'
                '    if (gCoreClusterType[c] == static_cast<uint8_t> (CLUSTER_TYPE_P)) {\n'
                '      targets[count++] = c;\n'
                '    }\n'
                '  }\n'
                '  if (count >= 2) { --count; }\n'
                '  if (count == 0) {\n'
                '    if (targetMaskOut != nullptr) { *targetMaskOut = 1U << (gBootLogicalId & 7); }\n'
                '    return gBootAffinity;\n'
                '  }\n'
                '  if (targetMaskOut != nullptr) {\n'
                '    uint32_t mask = 0;\n'
                '    for (unsigned i = 0; i < count; i++) { mask |= 1U << targets[i]; }\n'
                '    *targetMaskOut = mask;\n'
                '  }\n'
                '  return gCoreAffinity[targets[rrIndex % count]];\n'
                '}\n'
                'static uint64_t spiSelectPinnedAffinity (uint32_t intid, uint32_t rrIndex, uint32_t *pinMaskOut)\n'
                '{\n'
                '  if (gSpiPinArg != 0 && __atomic_load_n (&gSmpSpiReady, __ATOMIC_ACQUIRE) != 0) {\n'
                '    uint32_t targetCpu = 0;\n'
                '    if (intid == 115U) { targetCpu = 1U; }\n'
                '    else if (intid == 332U) { targetCpu = 2U; }\n'
                '    if (targetCpu != 0 && targetCpu != gBootLogicalId && targetCpu < 6U) {\n'
                '      const uint32_t online = __atomic_load_n (&gCoreOnlineMask, __ATOMIC_ACQUIRE);\n'
                '      if ((online & (1U << targetCpu)) != 0 &&\n'
                '          gCoreClusterType[targetCpu] == static_cast<uint8_t> (CLUSTER_TYPE_E) &&\n'
                '          gCoreAffinity[targetCpu] != gBootAffinity) {\n'
                '        if (pinMaskOut != nullptr) { *pinMaskOut |= (1U << targetCpu); }\n'
                '        return gCoreAffinity[targetCpu];\n'
                '      }\n'
                '    }\n'
                '  }\n'
                '  return spiSelectAffinity (rrIndex, nullptr);\n'
                '}'
            ),
            (
                '  gIdleLatencyNs = idleLatencyUs > 4000000U ? 4000000000U : idleLatencyUs * 1000U;',
                '  gIdleLatencyNs = idleLatencyUs > 4000000U ? 4000000000U : idleLatencyUs * 1000U;\n'
                '  int32_t spiCpu = 0;\n'
                '  if (PE_parse_boot_argn ("armcpu-spi-cpu", &spiCpu, sizeof (spiCpu))) { gSpiCpuArg = spiCpu; }\n'
                '  int32_t spiPin = 1;\n'
                '  if (PE_parse_boot_argn ("armcpu-spi-pin", &spiPin, sizeof (spiPin))) { gSpiPinArg = spiPin; }'
            ),
            (
                '  if (gStats) { info.processor_idle = &ArmCpu::idleNotify; }\n'
                '  __atomic_fetch_or (&gCoreSeen, 1U << (logicalId & 7), __ATOMIC_RELEASE);\n'
                '  setCPUNumber (info.log_id);',
                '  if (gStats) { info.processor_idle = &ArmCpu::idleNotify; }\n'
                '  gBootLogicalId = logicalId & 7;\n'
                '  gCoreAffinity[logicalId & 7] = static_cast<uint64_t> (physical) & 0xff00ffffffULL;\n'
                '  gCoreClusterType[logicalId & 7] = static_cast<uint8_t> (info.cluster_type);\n'
                '  __atomic_fetch_or (&gCoreSeen, 1U << (logicalId & 7), __ATOMIC_RELEASE);\n'
                '  setCPUNumber (info.log_id);'
            ),
            (
                '  if (gStats) { info.processor_idle = &ArmCpu::idleNotify; }\n'
                '  __atomic_fetch_or (&gCoreSeen, 1U << (logicalId & 7), __ATOMIC_RELEASE);\n'
                '  perfmon_interrupt_handler_func pmi = nullptr;',
                '  if (gStats) { info.processor_idle = &ArmCpu::idleNotify; }\n'
                '  gCoreAffinity[logicalId & 7] = affinity & 0xff00ffffffULL;\n'
                '  gCoreClusterType[logicalId & 7] = static_cast<uint8_t> (info.cluster_type);\n'
                '  __atomic_fetch_or (&gCoreSeen, 1U << (logicalId & 7), __ATOMIC_RELEASE);\n'
                '  perfmon_interrupt_handler_func pmi = nullptr;'
            ),
            (
                'void ArmCpu::startThread (void *argument, wait_result_t)',
                'static void retargetSpisAfterSmp (void)\n'
                '{\n'
                '  if (gDist == 0 || armcpu_gic_ready == 0) { return; }\n'
                '  IOLock *lock = spiRegistrationLock ();\n'
                '  if (lock == nullptr) { return; }\n'
                '  IOLockLock (lock);\n'
                '  gExpectedOnlineMask = __atomic_load_n (&gCoreOnlineMask, __ATOMIC_ACQUIRE);\n'
                '  __atomic_store_n (&gSmpSpiReady, 1U, __ATOMIC_RELEASE);\n'
                '  uint32_t targetMask = 0;\n'
                '  (void)spiSelectAffinity (0, &targetMask);\n'
                '  armcpu_spi_target_mask = targetMask;\n'
                '  if (gSpiCpuArg != 0 || gSpiPinArg != 0) {\n'
                '    const uint32_t used = __atomic_load_n (&gSpiUsed, __ATOMIC_ACQUIRE);\n'
                '    uint32_t moved = 0;\n'
                '    uint32_t pinMask = 0;\n'
                '    for (uint32_t slot = 0; slot < used; slot++) {\n'
                '      const uint32_t intid = gSpi[slot].id;\n'
                '      bool dup = false;\n'
                '      for (uint32_t prev = 0; prev < slot; prev++) {\n'
                '        if (gSpi[prev].id == intid) { gSpi[slot].targetAffinity = gSpi[prev].targetAffinity; dup = true; break; }\n'
                '      }\n'
                '      if (dup) { continue; }\n'
                '      const uint64_t target = spiSelectPinnedAffinity (intid, gSpiRrCursor++, &pinMask);\n'
                '      gSpi[slot].targetAffinity = target;\n'
                '      if (target != gBootAffinity) {\n'
                '        write64 (gDist, 0x6000 + 8 * intid, target);\n'
                '        ++moved;\n'
                '      }\n'
                '    }\n'
                '    if (moved != 0) { __asm__ volatile ("dsb sy" ::: "memory"); }\n'
                '    armcpu_spi_target_mask = targetMask | pinMask;\n'
                '    armcpu_spi_retargeted = moved;\n'
                '  }\n'
                '  IOLockUnlock (lock);\n'
                '}\n'
                'static void restoreSpisAfterSleep (void)\n'
                '{\n'
                '  if (gDist == 0 || armcpu_gic_ready == 0 || (gSpiCpuArg == 0 && gSpiPinArg == 0)) { return; }\n'
                '  const uint32_t online = __atomic_load_n (&gCoreOnlineMask, __ATOMIC_ACQUIRE);\n'
                '  if (gExpectedOnlineMask == 0 || (online & gExpectedOnlineMask) != gExpectedOnlineMask) { return; }\n'
                '  uint32_t pending = 1;\n'
                '  if (!__atomic_compare_exchange_n (&gSpiSleepPendingRestore, &pending, 0U, false, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) { return; }\n'
                '  const uint32_t used = __atomic_load_n (&gSpiUsed, __ATOMIC_ACQUIRE);\n'
                '  for (uint32_t slot = 0; slot < used; slot++) {\n'
                '    const uint32_t intid = gSpi[slot].id;\n'
                '    bool dup = false;\n'
                '    for (uint32_t prev = 0; prev < slot; prev++) {\n'
                '      if (gSpi[prev].id == intid) { dup = true; break; }\n'
                '    }\n'
                '    if (dup) { continue; }\n'
                '    const uint64_t target = gSpi[slot].targetAffinity;\n'
                '    if (target != 0 && target != gBootAffinity) { write64 (gDist, 0x6000 + 8 * intid, target); }\n'
                '  }\n'
                '  __asm__ volatile ("dsb sy" ::: "memory");\n'
                '}\n'
                'void ArmCpu::startThread (void *argument, wait_result_t)'
            ),
            (
                '  if (__atomic_add_fetch (&started, 1U, __ATOMIC_ACQ_REL) + 1 == ml_get_topology_info ()->num_cpus && edge != 0) {\n'
                '    ml_cpu_init_completed ();\n'
                '    armcpu_cpu_init_completed = 1;\n'
                '  }',
                '  if (__atomic_add_fetch (&started, 1U, __ATOMIC_ACQ_REL) + 1 == ml_get_topology_info ()->num_cpus) {\n'
                '    if (edge != 0) {\n'
                '      ml_cpu_init_completed ();\n'
                '      armcpu_cpu_init_completed = 1;\n'
                '    }\n'
                '    retargetSpisAfterSmp ();\n'
                '  }'
            ),
            (
                '    if (boot) { armcpu_smp_running = armcpu_smp_running + 1; }',
                '    if (boot) { armcpu_smp_running = armcpu_smp_running + 1; }\n'
                '    gCoreAffinity[logicalId & 7] = affinity & 0xff00ffffffULL;\n'
                '    __atomic_fetch_or (&gCoreOnlineMask, 1U << (logicalId & 7), __ATOMIC_RELEASE);\n'
                '    if (!boot) { restoreSpisAfterSleep (); }'
            ),
            (
                '  setCPUState (kIOCPUStateRunning);\n'
                '  bootInitialized = true;',
                '  setCPUState (kIOCPUStateRunning);\n'
                '  gCoreAffinity[logicalId & 7] = gBootAffinity;\n'
                '  __atomic_fetch_or (&gCoreOnlineMask, 1U << (logicalId & 7), __ATOMIC_RELEASE);\n'
                '  bootInitialized = true;'
            ),
            (
                '  uint64_t tickAt = tickTicks != 0 ? start + tickTicks : ARMCPU_SLEEP_NEVER;\n'
                '  for (unsigned w = 1; w < words; w++) { write32 (gDist, 0x180 + 4 * w, 0xffffffff); }\n'
                '  (void)waitClear (gDist, 0, 1U << 31);',
                '  uint64_t tickAt = tickTicks != 0 ? start + tickTicks : ARMCPU_SLEEP_NEVER;\n'
                '  for (unsigned w = 1; w < words; w++) { write32 (gDist, 0x180 + 4 * w, 0xffffffff); }\n'
                '  (void)waitClear (gDist, 0, 1U << 31);\n'
                '  if ((gSpiCpuArg != 0 || gSpiPinArg != 0) && __atomic_load_n (&gSmpSpiReady, __ATOMIC_ACQUIRE) != 0) {\n'
                '    __atomic_store_n (&gCoreOnlineMask, 1U << (gBootLogicalId & 7), __ATOMIC_RELEASE);\n'
                '    const uint32_t used = __atomic_load_n (&gSpiUsed, __ATOMIC_ACQUIRE);\n'
                '    for (uint32_t slot = 0; slot < used; slot++) {\n'
                '      write64 (gDist, 0x6000 + 8 * gSpi[slot].id, gBootAffinity);\n'
                '    }\n'
                '    __asm__ volatile ("dsb sy" ::: "memory");\n'
                '    __atomic_store_n (&gSpiSleepPendingRestore, 1U, __ATOMIC_RELEASE);\n'
                '  }'
            ),
            (
                '  write64 (gDist, 0x6000 + 8 * intid, gBootAffinity);\n'
                '  gSpi[used] = {intid, handler, context, 0};\n'
                '  __atomic_store_n (&gSpiUsed, used + 1, __ATOMIC_RELEASE);\n'
                '  __atomic_fetch_or (&gSpiRoutes[intid], 1U << used, __ATOMIC_RELEASE);',
                '  uint32_t attachPinMask = 0;\n'
                '  const uint64_t targetAffinity = (__atomic_load_n (&gSmpSpiReady, __ATOMIC_ACQUIRE) != 0 && (gSpiCpuArg != 0 || gSpiPinArg != 0))\n'
                '                                    ? spiSelectPinnedAffinity (intid, gSpiRrCursor++, &attachPinMask)\n'
                '                                    : gBootAffinity;\n'
                '  if (attachPinMask != 0) { armcpu_spi_target_mask |= attachPinMask; }\n'
                '  write64 (gDist, 0x6000 + 8 * intid, targetAffinity);\n'
                '  gSpi[used] = {intid, handler, context, 0, targetAffinity};\n'
                '  __atomic_store_n (&gSpiUsed, used + 1, __ATOMIC_RELEASE);\n'
                '  __atomic_fetch_or (&gSpiRoutes[intid], 1U << used, __ATOMIC_RELEASE);\n'
                '  if (targetAffinity != gBootAffinity) { armcpu_spi_retargeted = armcpu_spi_retargeted + 1; }'
            ),
            (
                '    gSpi[used] = {intid, handler, context, 0};\n'
                '    __atomic_store_n (&gSpiUsed, used + 1, __ATOMIC_RELEASE);',
                '    uint64_t existingTarget = gBootAffinity;\n'
                '    for (uint32_t slot = 0; slot < used; ++slot) {\n'
                '      if (gSpi[slot].id == intid) { existingTarget = gSpi[slot].targetAffinity; break; }\n'
                '    }\n'
                '    gSpi[used] = {intid, handler, context, 0, existingTarget};\n'
                '    __atomic_store_n (&gSpiUsed, used + 1, __ATOMIC_RELEASE);'
            ),
            (
                '    snprintf (row, size, "[cpu wake] ipi sent=%llu taken=%llu deferred=%llu cancel=%llu | sched init completed=%u | idle latency us=%u | psci ",\n'
                '              static_cast<unsigned long long> (sent), static_cast<unsigned long long> (taken),\n'
                '              static_cast<unsigned long long> (deferred), static_cast<unsigned long long> (cancelled), armcpu_cpu_init_completed,\n'
                '              gIdleLatencyNs / 1000U);',
                '    snprintf (row, size, "[cpu wake] ipi sent=%llu taken=%llu deferred=%llu cancel=%llu | sched init completed=%u | idle latency us=%u | spi_mask=0x%x moved=%u | psci ",\n'
                '              static_cast<unsigned long long> (sent), static_cast<unsigned long long> (taken),\n'
                '              static_cast<unsigned long long> (deferred), static_cast<unsigned long long> (cancelled), armcpu_cpu_init_completed,\n'
                '              gIdleLatencyNs / 1000U, armcpu_spi_target_mask, armcpu_spi_retargeted);'
            ),
        ]
        for old_a, new_a in armcpu_patches:
            if armcpu_text.count(old_a) != 1:
                print(f'WARNING: ArmCpu anchor skipped (upstream ArmCpu revision changed): {old_a[:72]!r}')
                armcpu_text = None
                break
            armcpu_text = armcpu_text.replace(old_a, new_a, 1)
        if armcpu_text is None:
            print('ArmCpu: keeping upstream libArmCpu.a unmodified')
        else:
            armcpu_out = ROOT / 'build/armcpu'
            armcpu_out.mkdir(parents=True, exist_ok=True)
            armcpu_src = armcpu_out / 'ArmCpu.wuji.cpp'
            armcpu_src.write_text(armcpu_text)
            armcpu_obj = armcpu_out / 'ArmCpu.o'
            compile_cpp(armcpu_src, armcpu_obj, extra=('-I', str(armcpu_dir)), size_opt=False)
            armcpu_archive = armcpu_out / 'libArmCpu.a'
            armcpu_archive.unlink(missing_ok=True)
            run(['xcrun', 'ar', 'rcs', armcpu_archive, armcpu_obj])
            print('ArmCpu: applied upstream 3c6a409 P-core SPI IRQ retargeting -> build/armcpu/libArmCpu.a')

# ==============================================================================
# 6. Archive into libNativeLegacyDisplay.late.a & libNativeLegacyDisplay.a
# ==============================================================================
archive = OUT / 'libNativeLegacyDisplay.late.a'
early = OUT / 'libNativeLegacyDisplay.a'
for a in (archive, early):
    a.unlink(missing_ok=True)
    run(['xcrun', 'ar', 'rcs', a, *board_objs])

(OUT / 'build-report.json').write_text(json.dumps({
    'target': 'macos-27.3-26C5035r' if MACOS else 'ipados-27.0.1-24A446',
    'arch': ARCH,
    'archive_sha256': sha(archive),
    'source_sha256': {
        'drivers/GopFramebuffer/NativeLegacyDisplay.cpp': sha(ROOT / 'drivers/GopFramebuffer/NativeLegacyDisplay.cpp'),
        'drivers/SoftwareAES/NativeAES.cpp': sha(ROOT / 'drivers/SoftwareAES/NativeAES.cpp'),
        'drivers/SoftwareAES/OriginalAESABI.h': sha(ROOT / 'drivers/SoftwareAES/OriginalAESABI.h'),
        'scripts/wuji_software_aes_probe.cpp': sha(SCRIPTS_DIR / 'wuji_software_aes_probe.cpp'),
        f'scripts/software-aes-{BUILD}.json': sha(AES_ABI_PATH),
    },
    'objects': len(board_objs),
    'display_abi_sha256': sha(ABI_PATH),
    'hid_abi_sha256': sha(HID_ABI_PATH),
    'hid_es_abi_sha256': None if MACOS else sha(HID_ES_ABI_PATH),
    'accel_abi_sha256': sha(ACCEL_ABI_PATH),
    'software_aes_abi_sha256': sha(AES_ABI_PATH),
    'net_ether_abi_sha256': sha(ETH_ABI_PATH) if MACOS else None,
    'gpu_fw_embedded': has_real_gpu_fw,
}, indent=2) + '\n')
print(f'PASS: wuji {BUILD} arm64e stack archived ({len(board_objs)} objects -> {archive.name})')
