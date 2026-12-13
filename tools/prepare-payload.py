#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Build the netrec injection payload directory for the sagit hybrid recovery.

Given the stock MI6 system image (ext4, readable with `debugfs`, no root needs)
and the TWRP base image (used only to know which shared libraries TWRP already
ships in /sbin), this script assembles a payload tree that can be fed directly
to `inject-netrec.py --inject`:

    /tmp/netrec-inject/
      sbin/wifi-load-recovery.sh              (R3 loader script, 0755)
      sbin/libnl.so, android.hardware...so    (resolved shared-library closure)
      sbin/netrec/lib/modules/qca_cld3_wlan.ko
      sbin/netrec/bin/{wpa_supplicant,iw,cnss-daemon,cnss_diag,tftp_server,rmt_storage}
      sbin/netrec/etc/WCNSS_qcom_cfg.ini
      etc/netrec/wifi.conf                    (SSID/PSK or static IP config)

It also writes `spec.json` and `init.fragment.rc` next to the payload (or to
the paths given) so the build command is copy-paste:

    python3 tools/prepare-payload.py \\
        --base artifacts/twrp-3.7.0_9-0-sagit.img \\
        --system-image $HOME/mi6-backup/partitions/system.img \\
        -o /tmp/netrec-inject

Binary/dependency notes:
  * The stock system partition image has its tree at the root (`/bin/iw`,
    `/lib64/libnl.so`, `/vendor/lib64/...`), NOT under `/system/...`.
  * Dependencies are resolved recursively with `readelf -d` over NEEDED entries
    and dumped with `debugfs`.  Libraries that the TWRP base already provides in
    /sbin are NOT duplicated (avoids shadowing TWRP's own Android-9 libs).
  * Everything lands flat in /sbin because the TWRP ramdisk linker searches
    /sbin (per init.rc `export LD_LIBRARY_PATH /sbin`).
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
from typing import Dict, List, Optional, Tuple

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bootimg                                    # noqa: E402
import cpio_newc                                  # noqa: E402

DEFAULT_STOCK_DIR = os.path.expanduser(os.environ.get("MI6_BACKUP_DIR", "~/mi6-backup")) + "/partitions"
DEFAULT_SYSTEM = os.path.join(DEFAULT_STOCK_DIR, "system.img")
DEFAULT_TWRP = os.path.join(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
    "artifacts", "twrp-3.7.0_9-0-sagit.img")
DEFAULT_ARTIFACTS = os.path.join(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "artifacts")
DEFAULT_TOOLS = os.path.dirname(os.path.abspath(__file__))

# (stock image path, payload relative path, mode)
BINARIES: List[Tuple[str, str, int]] = [
    ("/vendor/bin/hw/wpa_supplicant", "sbin/netrec/bin/wpa_supplicant", 0o755),
    ("/bin/iw", "sbin/netrec/bin/iw", 0o755),
    ("/vendor/bin/cnss-daemon", "sbin/netrec/bin/cnss-daemon", 0o755),
    ("/vendor/bin/cnss_diag", "sbin/netrec/bin/cnss_diag", 0o755),
    ("/vendor/bin/tftp_server", "sbin/netrec/bin/tftp_server", 0o755),
    ("/vendor/bin/rmt_storage", "sbin/netrec/bin/rmt_storage", 0o755),
]
LIB_SEARCH = ("/lib64", "/vendor/lib64", "/lib", "/vendor/lib")

WIFI_CONF = """\
# netrec Wi-Fi config (read by /sbin/wifi-load-recovery.sh).
# Fill SSID/PSK (WPA-PSK) or STATIC_IP/GATEWAY before flashing.
# There is no DHCP client in the TWRP ramdisk by default -> static IP is the
# reliable path; the loader script also tries udhcpc/dhcpcd if present.
WIFI_SSID=""
WIFI_PSK=""
STATIC_IP=""
NETMASK="255.255.255.0"
GATEWAY=""
ADB_PORT=5555
"""

INIT_FRAGMENT = """
# ---- netrec (appended by tools/inject-netrec.py) ----
service netrec-wifi /sbin/sh /sbin/wifi-load-recovery.sh
    user root
    group root system
    seclabel u:r:recovery:s0
    oneshot

on late-init
    start netrec-wifi
"""


class PayloadError(Exception):
    pass


def run(cmd: List[str]) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          check=False)


def system_stat(img: str, path: str) -> bool:
    proc = run(["debugfs", "-R", f"stat {path}", img])
    return b"Inode:" in proc.stdout


def system_dump(img: str, path: str, dest: str) -> bool:
    os.makedirs(os.path.dirname(dest) or ".", exist_ok=True)
    proc = run(["debugfs", "-R", f"dump {path} {dest}", img])
    if os.path.exists(dest) and os.path.getsize(dest) > 0:
        return True
    raise PayloadError(f"debugfs dump failed for {path}: "
                       f"{proc.stderr.decode('utf-8', 'replace').strip()[:300]}")


def readelf_needed(path: str) -> List[str]:
    proc = run(["readelf", "-d", path])
    out = proc.stdout.decode("utf-8", "replace")
    if proc.returncode != 0 and "NEEDED" not in out:
        raise PayloadError(f"readelf failed on {path}: "
                           f"{proc.stderr.decode('utf-8', 'replace').strip()[:300]}")
    needed: List[str] = []
    for line in out.splitlines():
        if "NEEDED" in line and "[" in line and "]" in line:
            name = line.rsplit("[", 1)[-1].rstrip("]").strip()
            if name:
                needed.append(name)
    return needed


def twrp_sbin_libs(base_image: Optional[str]) -> set:
    """Names of shared libs the TWRP base already carries in /sbin."""
    if not base_image or not os.path.isfile(base_image):
        return set()
    img = bootimg.BootImage.from_file(base_image)
    arc = cpio_newc.CpioArchive.parse(bootimg.decompress(img.ramdisk))
    libs = set()
    for e in arc.entries:
        if e.name.startswith("sbin/") and ".so" in e.name:
            libs.add(os.path.basename(e.name))
    return libs


def resolve_closure(system_img: str, binaries: Dict[str, str],
                    twrp_libs: set, dest_root: str,
                    verbose: bool = True) -> Dict[str, str]:
    """Resolve NEEDED closure for extracted binaries; dump missing libs."""
    queue: List[str] = []
    for path in binaries.values():
        queue.extend(readelf_needed(path))
    found: Dict[str, str] = {}
    missing: List[str] = []
    seen = set()
    while queue:
        name = queue.pop(0)
        if name in seen:
            continue
        seen.add(name)
        if name in twrp_libs:
            continue
        if "$" in name or "/" in name:
            missing.append(name)
            continue
        src = None
        for d in LIB_SEARCH:
            cand = f"{d}/{name}"
            if system_stat(system_img, cand):
                src = cand
                break
        if not src:
            missing.append(name)
            continue
        dst = os.path.join(dest_root, "sbin", name)
        system_dump(system_img, src, dst)
        os.chmod(dst, 0o644)
        found[name] = src
        queue.extend(readelf_needed(dst))
    if verbose:
        print(f"shared-library closure: {len(found)} extracted, "
              f"{len(missing)} not found")
        for n, s in sorted(found.items()):
            print(f"  + {n:55s} {s} ({os.path.getsize(os.path.join(dest_root, 'sbin', n))} B)")
        for n in missing:
            print(f"  !! missing: {n}")
    return found


def main(argv: Optional[List[str]] = None) -> int:
    p = argparse.ArgumentParser(
        prog="prepare-payload.py",
        description="assemble the netrec ramdisk payload from stock system.img",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=__doc__)
    p.add_argument("-o", "--output", required=True,
                   help="output payload directory (fed to inject-netrec.py --inject)")
    p.add_argument("--system-image", default=DEFAULT_SYSTEM,
                   help=f"stock system ext4 image (default {DEFAULT_SYSTEM})")
    p.add_argument("--base", default=DEFAULT_TWRP,
                   help="TWRP base image; used to avoid duplicating its /sbin libs")
    p.add_argument("--artifacts", default=DEFAULT_ARTIFACTS,
                   help="artifacts dir (qca ko, wifi-etc, bin fallbacks)")
    p.add_argument("--qca-ko", default=None,
                   help="qca_cld3_wlan.ko path (default: <artifacts>/qca_cld3_wlan.ko)")
    p.add_argument("--wifi-script", default=None,
                   help="wifi-load-recovery.sh path "
                        "(default: <tools>/wifi-load-recovery.sh if present)")
    p.add_argument("--wifi-etc", default=None,
                   help="dir with WCNSS_qcom_cfg.ini etc "
                        "(default: <artifacts>/wifi-etc)")
    p.add_argument("--spec-out", default=None,
                   help="where to write spec.json (default: <output>/spec.json)")
    p.add_argument("--init-fragment-out", default=None,
                   help="where to write init.fragment.rc "
                        "(default: <output>/init.fragment.rc)")
    p.add_argument("--no-cnss", action="store_true",
                   help="skip cnss-daemon/cnss_diag/tftp_server/rmt_storage")
    p.add_argument("--no-libs", action="store_true",
                   help="do not resolve shared-library closure")
    p.add_argument("--no-system-extract", action="store_true",
                   help="use <artifacts>/bin/*.bin binaries instead of system.img")
    p.add_argument("--quiet", action="store_true")
    args = p.parse_args(argv)

    out = os.path.abspath(args.output)
    os.makedirs(out, exist_ok=True)
    for d in ("sbin/netrec/bin", "sbin/netrec/lib/modules", "sbin/netrec/etc",
              "etc/netrec"):
        os.makedirs(os.path.join(out, d), exist_ok=True)
    artifacts = os.path.abspath(args.artifacts)
    tools = DEFAULT_TOOLS

    spec = {"defaults": {"file": {"uid": 0, "gid": 0, "mtime": 0}},
            "files": {}}

    def add_file(src: str, rel: str, mode: int) -> None:
        dst = os.path.join(out, rel)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.copyfile(src, dst)
        os.chmod(dst, mode)
        spec["files"]["/" + rel] = {"mode": f"0{mode:o}"}

    # ---- 1. qca_cld3_wlan.ko ------------------------------------------
    ko = args.qca_ko or os.path.join(artifacts, "qca_cld3_wlan.ko")
    if not os.path.isfile(ko):
        raise PayloadError(f"qca_cld3_wlan.ko not found: {ko}")
    add_file(ko, "sbin/netrec/lib/modules/qca_cld3_wlan.ko", 0o644)

    # ---- 2. wifi configs ----------------------------------------------
    wifi_etc = args.wifi_etc or os.path.join(artifacts, "wifi-etc")
    ini = os.path.join(wifi_etc, "WCNSS_qcom_cfg.ini")
    if os.path.isfile(ini):
        add_file(ini, "sbin/netrec/etc/WCNSS_qcom_cfg.ini", 0o644)
    with open(os.path.join(out, "etc/netrec/wifi.conf"), "w",
              encoding="utf-8") as f:
        f.write(WIFI_CONF)
    spec["files"]["/etc/netrec/wifi.conf"] = {"mode": "0644"}

    # ---- 3. wifi-load-recovery.sh -------------------------------------
    script = args.wifi_script or os.path.join(tools, "wifi-load-recovery.sh")
    if os.path.isfile(script):
        add_file(script, "sbin/wifi-load-recovery.sh", 0o755)
    else:
        print(f"warning: {script} not found; netrec image will lack the loader "
              f"script (R3 deliverable)", file=sys.stderr)

    # ---- 4. stock binaries + dependency closure -----------------------
    binaries: Dict[str, str] = {}
    if not args.no_system_extract and os.path.isfile(args.system_image):
        for src, rel, mode in BINARIES:
            if args.no_cnss and "/cnss" in src or src.endswith("tftp_server") \
                    or src.endswith("rmt_storage"):
                if args.no_cnss:
                    continue
            if not system_stat(args.system_image, src):
                print(f"warning: {src} not in {args.system_image}", file=sys.stderr)
                continue
            dst = os.path.join(out, rel)
            system_dump(args.system_image, src, dst)
            os.chmod(dst, mode)
            spec["files"]["/" + rel] = {"mode": f"0{mode:o}"}
            binaries[rel] = dst
        print(f"stock binaries extracted: {sorted(os.path.basename(p) for p in binaries)}")
        if not args.no_libs:
            twrp_libs = twrp_sbin_libs(args.base)
            if not args.quiet:
                print(f"TWRP base /sbin libs (skipped): {len(twrp_libs)}")
            resolve_closure(args.system_image, binaries, twrp_libs, out,
                            verbose=not args.quiet)
    else:
        # fallback: pre-extracted binaries in artifacts/bin
        bindir = os.path.join(artifacts, "bin")
        fallback = {
            "sbin/netrec/bin/wpa_supplicant": "wpa_supplicant",
            "sbin/netrec/bin/iw": "iw",
            "sbin/netrec/bin/cnss-daemon": "cnss-daemon",
            "sbin/netrec/bin/cnss_diag": "cnss_diag",
        }
        for rel, name in fallback.items():
            src = os.path.join(bindir, name)
            if os.path.isfile(src):
                add_file(src, rel, 0o755)
        print("warning: --no-system-extract/--no-libs: shared libs NOT resolved",
              file=sys.stderr)

    # ---- 5. spec + init fragment --------------------------------------
    # defaults live *next to* the payload dir, not inside it, so they are not
    # overlaid into the ramdisk by inject-netrec.py
    spec_out = args.spec_out or (out.rstrip("/") + "-spec.json")
    with open(spec_out, "w", encoding="utf-8") as f:
        json.dump(spec, f, indent=2)
        f.write("\n")
    frag_out = args.init_fragment_out or (out.rstrip("/") + "-init.fragment.rc")
    with open(frag_out, "w", encoding="utf-8") as f:
        f.write(INIT_FRAGMENT)

    # ---- report --------------------------------------------------------
    total = 0
    count = 0
    for dirpath, _dirnames, filenames in os.walk(out):
        for fn in filenames:
            total += os.path.getsize(os.path.join(dirpath, fn))
            count += 1
    print(f"payload ready   : {out}")
    print(f"                  {count} files, {total} B ({total/1024/1024:.2f} MiB) "
          f"before gzip")
    print(f"spec            : {spec_out}")
    print(f"init fragment   : {frag_out}")
    print("\nbuild the netrec image with:")
    print(f"  python3 tools/inject-netrec.py \\\n"
          f"      --base {os.path.relpath(os.path.abspath(args.base))} \\\n"
          f"      --kernel-from <stock recovery.img> \\\n"
          f"      --inject {out} --spec {spec_out} \\\n"
          f"      --append {frag_out}:/init.recovery.qcom.rc \\\n"
          f"      --partition-size 67108864 -o artifacts/netrec.img \\\n"
          f"      --report /tmp/netrec-build-report.json")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except PayloadError as exc:
        print(f"error: {exc}", file=sys.stderr)
        sys.exit(2)
