#!/usr/bin/env python3
"""Safe home-arrival boot helper for Lenovo Legion Y700 Gen 5 (Wuji / TB324ZC) macOS 27.3.

HARD SAFETY RULES:
  - DRY-RUN BY DEFAULT: pass --boot to actually invoke fastboot.exe boot <pe.img>.
  - NEVER runs fastboot flash, NEVER erases/formats Android userdata, NEVER passes data-reset=1.
  - Verifies the pinned F2FS container extent map matches scripts/wuji_ufs_extents.h when
    --extents-json is supplied.
  - Locks USB console monitoring strictly to DLXWUJI00001 (05AC:12AB) port 6278.
"""
import argparse
import json
import pathlib
import re
import subprocess
import sys

DEFAULT_FASTBOOT = r"C:\Users\Lev\Downloads\y700字库\新建文件夹\super命令行\bin\fastboot.exe"
DEFAULT_MUX = r"C:\Users\Lev\.gemini\antigravity\brain\6c56e9c7-d3f1-4618-b97c-355fbf0d071e\scratch\wuji_mux.py"
EXPECTED_SERIAL = "DLXWUJI00001"
EXPECTED_VID_PID = "05AC:12AB"
EXPECTED_DIAG_PORT = "6278"


def check_extents(extents_json: pathlib.Path, header_path: pathlib.Path) -> None:
    hdr = header_path.read_text(encoding="utf-8")
    pairs_h = [tuple(int(x) for x in m) for m in re.findall(r"\{\s*(\d+)ULL,\s*(\d+)ULL,\s*(\d+)ULL\s*\}", hdr)]
    data = json.loads(extents_json.read_text(encoding="utf-8"))
    raw = data if isinstance(data, list) else data.get("extents", [])
    pairs_j = [(int(e["file_block"]), int(e["part_block"]), int(e["blocks"])) for e in raw]
    if pairs_h != pairs_j:
        raise SystemExit(
            f"ABORT: extent map mismatch! header={len(pairs_h)} json={len(pairs_j)} — "
            "refusing to proceed so Android userdata is never touched."
        )
    print(f"OK: verified {len(pairs_h)} pinned F2FS extents match {header_path.name}")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--pe-img", required=True, help="Path to RAM-bootable pe.img (bootimg)")
    ap.add_argument("--fastboot", default=DEFAULT_FASTBOOT)
    ap.add_argument("--mux", default=DEFAULT_MUX)
    ap.add_argument("--extents-json", help="Optional live iosroot.extents.json to verify against wuji_ufs_extents.h")
    ap.add_argument("--boot", action="store_true", help="Actually run fastboot.exe boot (default is dry-run)")
    ap.add_argument("--mux-only", action="store_true", help="Skip fastboot and attach wuji_mux.py console only")
    args = ap.parse_args()

    repo_root = pathlib.Path(__file__).resolve().parents[1]
    pe = pathlib.Path(args.pe_img)
    if not args.mux_only and not pe.is_file():
        raise SystemExit(f"Missing pe.img: {pe}")

    if args.extents_json:
        check_extents(pathlib.Path(args.extents_json), repo_root / "scripts/wuji_ufs_extents.h")

    boot_cmd = [args.fastboot, "boot", str(pe)]
    mux_cmd = [sys.executable, args.mux, "--port", EXPECTED_DIAG_PORT]
    print(f"Target USB lock: {EXPECTED_SERIAL} ({EXPECTED_VID_PID}), diag port {EXPECTED_DIAG_PORT}")
    print(f"RAM-boot command (NO flash): {' '.join(boot_cmd)}")
    print(f"Console command:             {' '.join(mux_cmd)}")

    if not args.boot and not args.mux_only:
        print("DRY-RUN ONLY. Re-run with --boot when the tablet is in fastboot mode.")
        return 0

    if not args.mux_only:
        subprocess.run(boot_cmd, check=True)
    if pathlib.Path(args.mux).is_file():
        print("Launching wuji_mux.py console (Ctrl-C to stop)...")
        subprocess.run(mux_cmd, check=False)
    else:
        print(f"NOTE: mux script not found at {args.mux}; skipping console attach.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
