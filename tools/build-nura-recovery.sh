#!/usr/bin/env bash
# =============================================================================
# build-nura-recovery.sh — assemble the R13 "Nura netrec" network recovery image
#                          for Xiaomi Mi 6 (sagit / MSM8998) recovery slot.
#
# What it builds
#   artifacts/nura/netrec-nura.img — Android bootimg v0 (recovery layout):
#       kernel section = pmOS/Nura 6.0 Image.gz + appended sagit DTB
#       ramdisk section= self-built minimal initramfs (gzip cpio):
#           busybox.static + kmod/e2fsprogs/dosfstools/wpa_supplicant/iw/
#           dropbear + qrtr/rmtfs/tqftpserv/pd-mapper/diag-router,
#           all 269 kernel modules (.ko.xz, depmod'ed on the host),
#           small qcom/ath10k firmware, and tools/nura/{init,netrec-*.sh,
#           netrec-ctl, netrec-gui, netrec-gui.sh, gui-netrec-ctl.sh},
#           plus the GUI v3 web console: /usr/bin/netrec-web +
#           /usr/share/netrec-web/ (static frontend)
#
# Firmware strategy (see docs/nura-recovery.md)
#   The 56.4 MB single-file modem.mbn never enters the 64 MiB recovery slot.
#   At boot /init mounts the stock modem partition (192 MiB vfat) and links
#       /lib/firmware/qcom/msm8998/xiaomi/modem.mbn  -> stock modem.mdt
#       /lib/firmware/qcom/msm8998/xiaomi/modem.bNN  -> stock modem.bNN
#   The kernel's q6v5_mss split-loader path then loads the stock firmware
#   straight from the partition (verified against the 6.0 kernel source commit
#   90169e6e in R13; see tools/nura/fw-mdt-audit.py).
#   /cache/nura-fw/modem.mbn can override this with a single-file image.
#
# Inputs (all cached under $SRC = $HOME/mi6-src, not in git)
#   $SRC/pmrepo/apk/fast/linux-postmarketos-qcom-msm8998-6.0-r3.apk
#   $SRC/pmrepo/apk/fast/firmware-xiaomi-sagit-1-r2.apk
#   $SRC/pmrepo/apk/v2606/pd-mapper-1.1-r0.apk
#   $SRC/pmrepo/apk/v2606/qcom-diag-0_git20250324-r1.apk
#   $SRC/pmrepo/apk/apkstatic/sbin/apk.static  (aarch64, run via qemu-user)
#   Alpine v3.24 packages (mirrors) — only needed on the first run; afterwards
#   a ready-to-use userland snapshot is reused from $CACHE/rootfs-base-*.tar.gz
#
# Usage: tools/build-nura-recovery.sh [-h]
#          [--src DIR] [--out DIR] [--work DIR] [--cache DIR]
#          [--pubkey FILE] [--rebuild-rootfs] [--modem-img FILE]
#          [--no-reproducible] [--selftest]
#
# Defaults: --work defaults to <src>/r13/build and --cache to <src>/r13/cache
# after argument parsing, so passing --src also moves them unless --work /
# --cache (or $WORK / $CACHE) are given explicitly.
#
# Touch GUI: the prebuilt aarch64 binary defaults to tools/nura/netrec-gui.
# The public source export intentionally omits that binary.  Build it with
#   cd gui && ./build.sh aarch64      # -> gui/bin/netrec-gui-aarch64
# then copy it to tools/nura/netrec-gui, or set NETREC_GUI_BIN=<path> to use
# an existing aarch64 static netrec-gui binary.
#
# Web console (GUI v3): the prebuilt aarch64 binary defaults to
#   tools/nura/netrec-web-aarch64 (or NETREC_WEB_BIN=<path>); the static
#   frontend defaults to tools/nura/netrec-web/static/
#   (or NETREC_WEB_STATIC_DIR=<dir>).  Build the binary with:
#     PATH=gui/vendor/toolchain/bin:$PATH make -C tools/nura/netrec-web TARGET=aarch64
#
# --selftest runs host-side self-checks (keyless authorized_keys, safe git
# metadata + report JSON, shell syntax gate, conf timeout) and exits without
# building anything.
#
# Exit: 0 on success and all static self-checks pass.
# =============================================================================
set -euo pipefail
umask 022

VERSION="r32-gui-v3"
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_DIR=$(cd "$SCRIPT_DIR/.." && pwd)
TOOLS_DIR="$REPO_DIR/tools"
NURA_DIR="$TOOLS_DIR/nura"
BOOTIMG="$TOOLS_DIR/bootimg.py"

SRC=${SRC:-$HOME/mi6-src}
OUT=${OUT:-$REPO_DIR/artifacts/nura}
# WORK/CACHE are resolved after argument parsing so --src moves their defaults
# (R23 P2: previously expanded before --src was parsed).
WORK=${WORK:-}
CACHE=${CACHE:-}
PUBKEY=${PUBKEY:-}
MODEM_IMG=${MODEM_IMG:-}
GUI_BIN=${NETREC_GUI_BIN:-$NURA_DIR/netrec-gui}
WEB_BIN=${NETREC_WEB_BIN:-$NURA_DIR/netrec-web-aarch64}
WEB_STATIC_DIR=${NETREC_WEB_STATIC_DIR:-$NURA_DIR/netrec-web/static}
REBUILD_ROOTFS=0
REPRO=1
SELFTEST=0

PART_SIZE=67108864                    # recovery partition (GPT: sda15) = 64 MiB
MARGIN_MIN=$((2 * 1024 * 1024))       # keep >= 2 MiB headroom
PAGE_SIZE=4096
OFF_KERNEL=0x8000
OFF_RAMDISK=0x1000000
OFF_TAGS=0x100
ADDR_SECOND=0xf00000
OS_VERSION=0x10000133
CMDLINE="console=tty1 clk_ignore_unused modprobe.blacklist=ipa loglevel=7 printk.devkmsg=on"

KERNEL_APK_NAME="linux-postmarketos-qcom-msm8998-6.0-r3.apk"
FW_APK_NAME="firmware-xiaomi-sagit-1-r2.apk"
PDMAPPER_APK_NAME="pd-mapper-1.1-r0.apk"
QCOMDIAG_APK_NAME="qcom-diag-0_git20250324-r1.apk"
VMLINUZ_REL="boot/vmlinuz"
DTB_REL="boot/dtbs/qcom/msm8998-xiaomi-sagit.dtb"
MODULE_REL="lib/modules/6.0.0"
DTB_SIZE=74714

APK_MIRROR_MAIN="http://mirrors.aliyun.com/alpine/v3.24/main"
APK_MIRROR_COMM="http://mirrors.aliyun.com/alpine/v3.24/community"
PM_MIRROR="https://mirrors.ustc.edu.cn/postmarketos/v26.06/aarch64"
APK_PACKAGES="busybox-static musl kmod e2fsprogs dosfstools wpa_supplicant iw dropbear qrtr qrtr-libs rmtfs tqftpserv"

# Progress/diagnostic output goes to stderr: command substitutions such as
# KERNEL_APK=$(find_or_fetch ...) must capture only the path on stdout
# (R23 P1-4: msg on stdout polluted the capture and broke cold-cache builds).
msg()  { printf '\033[1;34m[build]\033[0m %s\n' "$*" >&2; }
ok()   { printf '\033[1;32m[ ok  ]\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33m[warn ]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[fail ]\033[0m %s\n' "$*" >&2; exit 1; }
usage() { sed -n '2,/^# Exit:/p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage ;;
        --src) SRC=$2; shift 2 ;;
        --out) OUT=$2; shift 2 ;;
        --work) WORK=$2; shift 2 ;;
        --cache) CACHE=$2; shift 2 ;;
        --pubkey) PUBKEY=$2; shift 2 ;;
        --modem-img) MODEM_IMG=$2; shift 2 ;;
        --rebuild-rootfs) REBUILD_ROOTFS=1; shift ;;
        --no-reproducible) REPRO=0; shift ;;
        --selftest) SELFTEST=1; shift ;;
        *) die "unknown argument: $1 (try --help)" ;;
    esac
done

# Resolve WORK/CACHE after argument parsing so `--src DIR` also moves the
# default build/cache directories (R23 P2).  Explicit --work/--cache or an
# environment $WORK/$CACHE still win.
[ -n "$WORK" ] || WORK=$SRC/r13/build
[ -n "$CACHE" ] || CACHE=$SRC/r13/cache

ROOT="$WORK/root"
EXTRACT="$WORK/extract"
VERIFY="$WORK/verify"
RAMDISK_GZ="$WORK/ramdisk.cpio.gz"
RAMDISK_CPIO="$WORK/ramdisk.cpio"
KERNEL_BLOB="$WORK/Image.gz-dtb"
IMAGE="$OUT/netrec-nura.img"
REPORT="$OUT/netrec-nura.build.json"

need_cmd() { command -v "$1" >/dev/null 2>&1 || die "missing host command: $1"; }
sha() { sha256sum "$1" | cut -d' ' -f1; }
md5() { md5sum "$1" | cut -d' ' -f1; }
fsize() { stat -c%s "$1"; }

# SSHD public key search order: --pubkey, then $SSH_KEY_HOME, then
# $SSH_KEY_CACHE.  The two fallback paths are overridable for --selftest.
SSH_KEY_HOME=${SSH_KEY_HOME:-$HOME/.ssh/id_ed25519.pub}
SSH_KEY_CACHE=${SSH_KEY_CACHE:-$CACHE/netrec_ssh.pub}
# Optional git (not in need_cmd: a source tarball without .git must still
# build; the report then records rev=unknown, dirty_files=0).  GIT_BIN is a
# --selftest hook to simulate a missing git.
GIT_BIN=${GIT_BIN:-git}

download() {
    url=$1; file=$2
    [ -s "$file" ] && return 0
    mkdir -p "$(dirname "$file")"
    need_cmd curl
    msg "download $(basename "$file")"
    curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 -o "$file.part" "$url" >&2 \
        || { rm -f "$file.part"; return 1; }
    mv "$file.part" "$file"
}

# Echo the local cache path (stdout) on success.  Every progress/diagnostic
# message from download()/msg()/ok()/warn() goes to stderr, so callers can use
# `apk=$(find_or_fetch ...)` safely even on a cold cache.
find_or_fetch() {
    name=$1; shift
    for cand in "$@"; do
        [ -s "$cand" ] && { echo "$cand"; return 0; }
    done
    dest="$CACHE/apk/$name"
    case "$name" in
        linux-postmarketos-qcom-msm8998-*.apk|firmware-xiaomi-sagit-*.apk|\
        pd-mapper-*.apk|qcom-diag-*.apk)
            download "$PM_MIRROR/$name" "$dest" || return 1 ;;
        *)
            download "$APK_MIRROR_MAIN/aarch64/$name" "$dest" \
                || download "$APK_MIRROR_COMM/aarch64/$name" "$dest" || return 1 ;;
    esac
    echo "$dest"
}

# Resolve the authorized_keys source and install it (R23 P1-6).
# When no key is available an empty 0600 authorized_keys is still created:
# later steps require the file to exist, and R19 login uses the per-boot
# random 6-digit code (no fixed build-time password).
install_authorized_keys() {
    KEYFILE=""
    if [ -n "$PUBKEY" ] && [ -s "$PUBKEY" ]; then
        KEYFILE=$PUBKEY
    elif [ -s "$SSH_KEY_HOME" ]; then
        KEYFILE="$SSH_KEY_HOME"
    elif [ -s "$SSH_KEY_CACHE" ]; then
        KEYFILE="$SSH_KEY_CACHE"
    fi
    mkdir -p "$ROOT/root/.ssh" "$ROOT/etc/dropbear"
    chmod 0700 "$ROOT/root/.ssh" "$ROOT/etc/dropbear"
    if [ -n "$KEYFILE" ]; then
        cat "$KEYFILE" > "$ROOT/root/.ssh/authorized_keys"
        chmod 0600 "$ROOT/root/.ssh/authorized_keys"
        KEYFP=$(ssh-keygen -lf "$KEYFILE" 2>/dev/null | awk '{print $2}' || true)
        ok "authorized_keys <- $KEYFILE (fingerprint ${KEYFP:-unknown})"
    else
        : > "$ROOT/root/.ssh/authorized_keys"
        chmod 0600 "$ROOT/root/.ssh/authorized_keys"
        warn "no ssh public key found (--pubkey, $SSH_KEY_HOME and $SSH_KEY_CACHE absent); created an empty authorized_keys. SSH login uses the per-boot random 6-digit code + optional public key: the code is published as /cache/nura-ssh-code.txt, SSH_CODE= in /run/netrec.status and in the netrec log (there is no fixed build-time password). Pass --pubkey FILE to enable key login."
    fi
    return 0
}

# Git metadata for the build report (R23 P1-7).  Never fails under
# `set -euo pipefail`; without git (source tarball) rev=unknown, dirty=0.
git_rev_safe() {
    local rev=""
    if command -v "$GIT_BIN" >/dev/null 2>&1; then
        rev=$("$GIT_BIN" -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null) || rev=""
    fi
    case "$rev" in
        ''|*[!0-9a-f]*) printf 'unknown' ;;
        *) printf '%s' "$rev" ;;
    esac
}

git_dirty_count_safe() {
    local out="" n=0
    if command -v "$GIT_BIN" >/dev/null 2>&1; then
        out=$("$GIT_BIN" -C "$REPO_DIR" status --porcelain 2>/dev/null) || out=""
    fi
    if [ -n "$out" ]; then
        n=$(printf '%s\n' "$out" | wc -l | tr -d ' ')
    fi
    case "$n" in
        ''|*[!0-9]*) n=0 ;;
    esac
    printf '%s' "$n"
}

# NETREC_TIMEOUT (seconds) from /etc/netrec/netrec.conf; report default 240.
read_netrec_timeout() {
    local conf=${1:-} val=""
    if [ -n "$conf" ] && [ -r "$conf" ]; then
        val=$(sed -n 's/^[[:space:]]*NETREC_TIMEOUT=[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$conf" | head -n 1)
    fi
    [ -n "$val" ] || val=240
    printf '%s' "$val"
}

# Shell syntax gate for all shipped scripts (R23 P2): host `sh -n` always;
# additionally the image's own busybox ash under qemu-aarch64-static when a
# rootfs busybox is available.  Arguments are script paths.
check_shell_syntax() {
    local f
    for f in "$@"; do
        [ -f "$f" ] || continue
        sh -n "$f" || { printf 'shell syntax error (host sh): %s\n' "$f" >&2; return 1; }
        if [ -n "${ROOT:-}" ] && [ -x "$ROOT/bin/busybox.static" ] &&
                command -v qemu-aarch64-static >/dev/null 2>&1; then
            qemu-aarch64-static "$ROOT/bin/busybox.static" sh -n "$f" 2>/dev/null ||
                { printf 'shell syntax error (image busybox ash): %s\n' "$f" >&2; return 2; }
        fi
    done
    return 0
}

# All shell scripts shipped in the initramfs (plus tools/nura/*.sh helpers):
# the build's syntax gate (step 7) and --selftest both iterate this list.
collect_shell_scripts() {
    local f
    for f in "$NURA_DIR"/*.sh "$NURA_DIR/init" "$NURA_DIR/netrec-ctl" \
             "$NURA_DIR"/etc/netrec/*.sh; do
        [ -f "$f" ] && printf '%s\n' "$f"
    done
}

# ---- build report (R23 P1-7: safe git metadata + robust JSON) ---------------
write_build_report() {
    export REPORT IMAGE IMG_MD5 IMG_SHA256 IMAGE_SIZE PART_SIZE MARGIN_MIN \
           KERNEL_APK FW_APK VMLINUZ_REL KERNEL_DIR KERNEL_DTB_SIZE_FIXED \
           MODCOUNT MOD_BYTES FW_BYTES KERNEL_BYTES RAMDISK_BYTES CPIO_BYTES \
           CPIO_FILES DEPLINES KEYFILE BB_LINKS MODEM_AUDIT CMDLINE OS_VERSION \
           OFF_KERNEL OFF_RAMDISK OFF_TAGS PAGE_SIZE VERSION GIT_REV GIT_DIRTY \
           KERNEL_VMLINUZ KERNEL_DTB KVER MODULE_REL WATCHDOG_TIMEOUT \
           GUI_BIN GUI_SOURCE WEB_BIN WEB_SOURCE WEB_STATIC_DIR
    python3 - <<'PY' || die "report generation failed"
import hashlib, json, os, sys

def md5(p):
    h = hashlib.md5()
    with open(p, 'rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            h.update(chunk)
    return h.hexdigest()

def sha256(p):
    h = hashlib.sha256()
    with open(p, 'rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            h.update(chunk)
    return h.hexdigest()

def to_int(v, default=0):
    try:
        return int(str(v).strip())
    except Exception:
        return default

e = os.environ
git_rev = (e.get('GIT_REV') or 'unknown').strip() or 'unknown'
dirty = to_int(e.get('GIT_DIRTY'), 0)
if dirty < 0:
    dirty = 0
gui_path = e.get('GUI_BIN', '')
web_path = e.get('WEB_BIN', '')
web_static = e.get('WEB_STATIC_DIR', '')
web_files = 0
web_bytes = 0
if web_static and os.path.isdir(web_static):
    for _r, _ds, _fs in os.walk(web_static):
        for _f in _fs:
            _p = os.path.join(_r, _f)
            if os.path.isfile(_p):
                web_files += 1
                web_bytes += os.path.getsize(_p)
rep = {
    'builder': 'mi6-netrec/tools/build-nura-recovery.sh',
    'version': e['VERSION'],
    'git': {'rev': git_rev, 'dirty_files': dirty},
    'gui': {
        'binary': os.path.basename(gui_path) if gui_path else '',
        'source': e.get('GUI_SOURCE', ''),
        'sha256': sha256(gui_path) if gui_path and os.path.isfile(gui_path) else '',
    },
    'web': {
        'binary': os.path.basename(web_path) if web_path else '',
        'source': e.get('WEB_SOURCE', ''),
        'sha256': sha256(web_path) if web_path and os.path.isfile(web_path) else '',
        'static': {'path': 'tools/nura/netrec-web/static',
                   'files': web_files, 'bytes': web_bytes},
        'port': 8080,
    },
    'image': {
        'path': e['IMAGE'],
        'size': to_int(e['IMAGE_SIZE']),
        'partition_size': to_int(e['PART_SIZE']),
        'margin_bytes': to_int(e['PART_SIZE']) - to_int(e['IMAGE_SIZE']),
        'md5': e['IMG_MD5'],
        'sha256': e['IMG_SHA256'],
    },
    'kernel': {
        'source_apk': os.path.basename(e['KERNEL_APK']),
        'version_string': e.get('KVER', ''),
        'vmlinuz': {'bytes': os.path.getsize(e['KERNEL_VMLINUZ']),
                    'md5': md5(e['KERNEL_VMLINUZ'])},
        'sagit_dtb': {'bytes': os.path.getsize(e['KERNEL_DTB']),
                      'md5': md5(e['KERNEL_DTB'])},
        'kernel_blob_bytes': to_int(e['KERNEL_BYTES']),
        'append_dtb': True,
    },
    'bootimg': {
        'header_version': 0, 'pagesize': to_int(e['PAGE_SIZE']),
        'kernel_offset': e['OFF_KERNEL'], 'ramdisk_offset': e['OFF_RAMDISK'],
        'tags_offset': e['OFF_TAGS'], 'os_version': e['OS_VERSION'],
        'cmdline': e['CMDLINE'],
    },
    'ramdisk': {
        'cpio_bytes': to_int(e['CPIO_BYTES']),
        'gzip_bytes': to_int(e['RAMDISK_BYTES']),
        'entries': to_int(e['CPIO_FILES']),
    },
    'modules': {'count': to_int(e['MODCOUNT']), 'bytes': to_int(e['MOD_BYTES']),
                'dep_entries': to_int(e['DEPLINES'])},
    'firmware': {
        'in_image_bytes': to_int(e['FW_BYTES']),
        'in_image': ['ath10k/WCN3990/hw1.0/board-2.bin',
                     'ath10k/WCN3990/hw1.0/firmware-5.bin'],
        'runtime_from_stock_partition': ['qcom/msm8998/xiaomi/mba.mbn',
                     'qcom/msm8998/xiaomi/wlanmdsp.mbn',
                     'qcom/msm8998/xiaomi/modemuw.jsn',
                     'qcom/msm8998/xiaomi/modem.mdt + modem.bNN'],
        'modem_at_runtime': 'stock modem partition (vfat, GPT sde41) -> '
                            'modem.mbn=symlink modem.mdt + modem.bNN symlinks; '
                            'kernel 6.0 q6v5_mss split loader',
        'modem_mbn_56mb_in_image': False,
        'split_audit': e['MODEM_AUDIT'],
    },
    'userland': {
        'distro': 'Alpine v3.24 aarch64 (musl)',
        'packages': ['busybox-static', 'musl', 'kmod', 'e2fsprogs',
                     'dosfstools', 'wpa_supplicant', 'iw', 'dropbear',
                     'qrtr', 'qrtr-libs', 'rmtfs', 'tqftpserv',
                     'pd-mapper (pmOS v26.06)', 'qcom-diag (pmOS v26.06)'],
        'busybox_symlinks_in_bin': to_int(e['BB_LINKS']),
        'authorized_key_source': e['KEYFILE'] or '(none: empty authorized_keys; per-boot 6-digit code only)',
        'sshd': 'dropbear ports 22, 2222, root login (per-boot random 6-digit code + optional authorized_keys)',
    },
    'runtime': {
        'wifi': 'open SSID MyRouter-2.4G / MyRouter-5G; a GUI-saved '
                'profile (/cache/nura-wifi.conf) is preferred at boot and a '
                'failing saved profile is quarantined (.bad) with automatic '
                'fallback to /etc/netrec/wpa_supplicant.conf',
        'static_ip': '192.168.2.240/24 gw 192.168.2.1',
        'logs': ['/cache/nura-netrec.log', '/cache/nura-dmesg.log'],
        'online': 'ONLINE marker (/run/netrec.online) or (wlan0 associated + usable IPv4 + sshd listening)',
        'watchdog': {'timeout_s': to_int(e.get('WATCHDOG_TIMEOUT'), 240),
                     'fallback': 'zero misc BCB (/dev/sda9 first 4 KiB), sync, reboot -f -> Android'},
        'partition_facts': {'recovery': '/dev/sda15 (64 MiB)',
                            'cache': '/dev/sda16 (ext4 256 MiB)',
                            'misc': '/dev/sda9 (4 MiB)',
                            'modem': '/dev/sde41 (vfat 192 MiB)'},
    },
    'host': {'python': os.sys.version.split()[0]},
}
with open(e['REPORT'], 'w') as f:
    json.dump(rep, f, indent=2)
print('report written:', e['REPORT'], file=sys.stderr)
PY
}

# ---- host self-test (--selftest) -------------------------------------------
ST_PASS=0
ST_FAIL=0
st_pass() { ST_PASS=$((ST_PASS + 1)); printf 'SELFTEST PASS  %s\n' "$1"; }
st_fail() { ST_FAIL=$((ST_FAIL + 1)); printf 'SELFTEST FAIL  %s\n' "$1"; }

run_selftest() {
    local st_dir st_root_save st_repo_save st_git_save
    local st_pub_save st_home_save st_cache_save st_keyfile_save st_rep_save
    local -a st_scripts
    st_dir=$(mktemp -d "${TMPDIR:-/tmp}/netrec-build-selftest.XXXXXX") ||
        die "selftest: mktemp failed"
    ST_PASS=0
    ST_FAIL=0
    printf '== build script self-test ==\n'
    printf '   script: %s\n' "$0"

    # --- 1. shell syntax gate function ------------------------------------
    printf '#!/bin/sh\necho ok\n' >"$st_dir/ok.sh"
    printf '#!/bin/sh\nif then\n' >"$st_dir/bad.sh"
    st_root_save=${ROOT:-}
    ROOT=""
    if check_shell_syntax "$st_dir/ok.sh" >/dev/null 2>&1; then
        st_pass "syntax gate accepts a valid script (host sh)"
    else
        st_fail "syntax gate accepts a valid script (host sh)"
    fi
    if check_shell_syntax "$st_dir/bad.sh" >/dev/null 2>&1; then
        st_fail "syntax gate rejects a broken script"
    else
        st_pass "syntax gate rejects a broken script"
    fi
    while IFS= read -r st_f; do
        [ -n "$st_f" ] && st_scripts+=("$st_f")
    done < <(collect_shell_scripts)
    if [ "${#st_scripts[@]}" -gt 0 ] && check_shell_syntax "${st_scripts[@]}" >/dev/null 2>&1; then
        st_pass "all repo shell scripts pass host sh -n (${#st_scripts[@]} files)"
    else
        st_fail "all repo shell scripts pass host sh -n"
    fi
    ROOT=$st_root_save

    # --- 2. authorized_keys: keyless branch must still create the file -----
    st_root_save=${ROOT:-}
    st_keyfile_save=${KEYFILE:-}
    st_pub_save=${PUBKEY:-}
    st_home_save=$SSH_KEY_HOME
    st_cache_save=$SSH_KEY_CACHE
    ROOT="$st_dir/root-nokey"
    PUBKEY=""
    SSH_KEY_HOME="$st_dir/no-such-home-key.pub"
    SSH_KEY_CACHE="$st_dir/no-such-cache-key.pub"
    if install_authorized_keys >"$st_dir/ak-nokey.log" 2>&1 &&
       [ -f "$ROOT/root/.ssh/authorized_keys" ] &&
       [ ! -s "$ROOT/root/.ssh/authorized_keys" ] &&
       [ "$(stat -c %a "$ROOT/root/.ssh/authorized_keys")" = "600" ] &&
       [ -z "$KEYFILE" ] &&
       grep -q 'empty authorized_keys' "$st_dir/ak-nokey.log" &&
       grep -q 'random 6-digit code' "$st_dir/ak-nokey.log"; then
        st_pass "keyless: empty 0600 authorized_keys + random 6-digit code warning"
    else
        st_fail "keyless: empty 0600 authorized_keys + random 6-digit code warning"
    fi
    printf 'test-selftest-pubkey-fixture\n' \
        >"$st_dir/selftest.pub"
    ROOT="$st_dir/root-key"
    PUBKEY="$st_dir/selftest.pub"
    if install_authorized_keys >"$st_dir/ak-key.log" 2>&1 &&
       cmp -s "$st_dir/selftest.pub" "$ROOT/root/.ssh/authorized_keys" &&
       [ "$(stat -c %a "$ROOT/root/.ssh/authorized_keys")" = "600" ] &&
       [ "$KEYFILE" = "$st_dir/selftest.pub" ] &&
       grep -q 'authorized_keys <-' "$st_dir/ak-key.log"; then
        st_pass "pubkey: authorized_keys copied from --pubkey (0600)"
    else
        st_fail "pubkey: authorized_keys copied from --pubkey (0600)"
    fi
    ROOT=$st_root_save
    KEYFILE=$st_keyfile_save
    PUBKEY=$st_pub_save
    SSH_KEY_HOME=$st_home_save
    SSH_KEY_CACHE=$st_cache_save

    # --- 3. git metadata: no-git fallback + real counts ---------------------
    st_git_save=$GIT_BIN
    st_repo_save=$REPO_DIR
    GIT_BIN="$st_dir/no-such-git"
    if [ "$(git_rev_safe)" = "unknown" ] && [ "$(git_dirty_count_safe)" = "0" ]; then
        st_pass "git absent: rev=unknown, dirty=0 (pipefail-safe)"
    else
        st_fail "git absent: rev=unknown, dirty=0 (pipefail-safe)"
    fi
    GIT_BIN=$st_git_save
    if command -v "$GIT_BIN" >/dev/null 2>&1; then
        st_rev=$(git_rev_safe)
        st_dirty=$(git_dirty_count_safe)
        case "$st_dirty" in
            ''|*[!0-9]*) st_dirty=bad ;;
        esac
        if [ "$st_rev" != "unknown" ] && [ "$st_dirty" != "bad" ]; then
            st_pass "git present: rev=$st_rev dirty=$st_dirty"
        else
            st_fail "git present: rev=$st_rev dirty=$st_dirty"
        fi
        mkdir -p "$st_dir/gitrepo"
        "$GIT_BIN" -C "$st_dir/gitrepo" init -q >/dev/null 2>&1
        printf 'one\n' >"$st_dir/gitrepo/f"
        "$GIT_BIN" -C "$st_dir/gitrepo" add -A >/dev/null 2>&1
        "$GIT_BIN" -C "$st_dir/gitrepo" -c user.name=selftest -c user.email=selftest@example \
            commit -qm init >/dev/null 2>&1
        REPO_DIR="$st_dir/gitrepo"
        st_d0=$(git_dirty_count_safe)
        printf 'two\n' >>"$st_dir/gitrepo/f"
        st_d1=$(git_dirty_count_safe)
        "$GIT_BIN" -C "$st_dir/gitrepo" add -A >/dev/null 2>&1
        "$GIT_BIN" -C "$st_dir/gitrepo" -c user.name=selftest -c user.email=selftest@example \
            commit -qm second >/dev/null 2>&1
        st_d2=$(git_dirty_count_safe)
        if [ "$st_d0" = "0" ] && [ "$st_d1" = "1" ] && [ "$st_d2" = "0" ]; then
            st_pass "git dirty count: clean=0, modified=1, committed=0"
        else
            st_fail "git dirty count: clean=$st_d0 modified=$st_d1 committed=$st_d2"
        fi
        REPO_DIR=$st_repo_save
    else
        st_pass "git binary absent on host: real-repo count check skipped"
    fi

    # --- 4. NETREC_TIMEOUT from conf ---------------------------------------
    if [ "$(read_netrec_timeout "$NURA_DIR/etc/netrec/netrec.conf")" = "240" ]; then
        st_pass "read_netrec_timeout: repo netrec.conf -> 240"
    else
        st_fail "read_netrec_timeout: repo netrec.conf -> 240"
    fi
    printf 'NETREC_TIMEOUT=300\n' >"$st_dir/timeout.conf"
    if [ "$(read_netrec_timeout "$st_dir/timeout.conf")" = "300" ] &&
       [ "$(read_netrec_timeout "$st_dir/no-such.conf")" = "240" ]; then
        st_pass "read_netrec_timeout: custom conf 300, missing conf default 240"
    else
        st_fail "read_netrec_timeout: custom conf 300, missing conf default 240"
    fi

    # --- 5. report JSON without git (and with a malformed dirty value) -----
    mkdir -p "$st_dir/rpt"
    : >"$st_dir/rpt/img"
    : >"$st_dir/rpt/vmlinuz"
    : >"$st_dir/rpt/dtb"
    : >"$st_dir/rpt/gui"
    st_rep_save=$REPORT
    REPORT="$st_dir/rpt/build.json"
    IMAGE="$st_dir/rpt/img"
    IMAGE_SIZE=1048576
    PART_SIZE=67108864
    IMG_MD5=$(md5 "$IMAGE")
    IMG_SHA256=$(sha "$IMAGE")
    KERNEL_APK="$st_dir/rpt/kernel.apk"
    FW_APK="$st_dir/rpt/fw.apk"
    VMLINUZ_REL="boot/vmlinuz"
    KERNEL_DIR="$st_dir/rpt"
    KERNEL_DTB_SIZE_FIXED=74714
    MODCOUNT=269
    MOD_BYTES=1
    FW_BYTES=1
    KERNEL_BYTES=1
    RAMDISK_BYTES=1
    CPIO_BYTES=1
    CPIO_FILES=1
    DEPLINES=1
    KEYFILE=""
    BB_LINKS=1
    MODEM_AUDIT="skipped (no --modem-img)"
    CMDLINE="console=tty1"
    OS_VERSION=0x10000133
    OFF_KERNEL=0x8000
    OFF_RAMDISK=0x1000000
    OFF_TAGS=0x100
    PAGE_SIZE=4096
    VERSION="selftest"
    KERNEL_VMLINUZ="$st_dir/rpt/vmlinuz"
    KERNEL_DTB="$st_dir/rpt/dtb"
    KVER="Linux version selftest"
    MODULE_REL="lib/modules/6.0.0"
    WATCHDOG_TIMEOUT=$(read_netrec_timeout "$NURA_DIR/etc/netrec/netrec.conf")
    GUI_BIN="$st_dir/rpt/gui"
    GUI_SOURCE="tools/nura/netrec-gui"
    WEB_BIN="$st_dir/rpt/netrec-web-aarch64"
    WEB_SOURCE="tools/nura/netrec-web-aarch64"
    WEB_STATIC_DIR="$st_dir/rpt/static"
    GIT_REV="unknown"
    GIT_DIRTY="0"
    if write_build_report >"$st_dir/rpt/report.log" 2>&1 &&
       python3 - "$REPORT" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    d = json.load(f)
assert d['git']['rev'] == 'unknown', d['git']
assert d['git']['dirty_files'] == 0, d['git']
assert isinstance(d['git']['dirty_files'], int), d['git']
assert d['runtime']['watchdog']['timeout_s'] == 240, d['runtime']['watchdog']
assert '6-digit' in d['userland']['sshd'], d['userland']['sshd']
assert 'empty authorized_keys' in d['userland']['authorized_key_source']
assert d['gui']['source'] == 'tools/nura/netrec-gui', d['gui']
assert d['web']['source'] == 'tools/nura/netrec-web-aarch64', d['web']
assert d['web']['binary'] == 'netrec-web-aarch64', d['web']
assert d['web']['port'] == 8080, d['web']
PY
    then
        st_pass "report JSON: no-git rev=unknown dirty=0 timeout=240 gui/web/sshd metadata"
    else
        st_fail "report JSON: no-git rev=unknown dirty=0 timeout=240 gui/web/sshd metadata"
    fi
    GIT_DIRTY="?"
    if write_build_report >"$st_dir/rpt/report2.log" 2>&1 &&
       python3 - "$REPORT" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    d = json.load(f)
assert d['git']['dirty_files'] == 0, d['git']
PY
    then
        st_pass "report JSON: non-numeric GIT_DIRTY tolerated (dirty_files=0)"
    else
        st_fail "report JSON: non-numeric GIT_DIRTY tolerated (dirty_files=0)"
    fi
    REPORT=$st_rep_save

    rm -rf "$st_dir"
    printf 'SELFTEST RESULT: %d passed, %d failed\n' "$ST_PASS" "$ST_FAIL"
    [ "$ST_FAIL" -eq 0 ]
}

# --selftest: run host-side checks and exit before touching inputs/output.
if [ "$SELFTEST" -eq 1 ]; then
    if run_selftest; then exit 0; else exit 1; fi
fi

# ---------------------------------------------------------------------------
msg "build-nura-recovery $VERSION"
msg "  repo  = $REPO_DIR"
msg "  src   = $SRC"
msg "  work  = $WORK"
msg "  cache = $CACHE"
msg "  out   = $OUT"
[ -f "$BOOTIMG" ] || die "missing $BOOTIMG"
[ -d "$NURA_DIR" ] || die "missing $NURA_DIR"
for f in init netrec-common.sh netrec-devs.sh netrec-fw.sh netrec-net.sh \
         netrec-ssh.sh netrec-wifi.sh netrec-watchdog.sh netrec-ctl \
         netrec-gui.sh gui-netrec-ctl.sh \
         check-rootfs.py fw-mdt-audit.py patch-dtb-reserved.py; do
    [ -f "$NURA_DIR/$f" ] || die "missing tools/nura/$f"
done
for f in etc/netrec/netrec.conf etc/netrec/wpa_supplicant.conf etc/profile; do
    [ -f "$NURA_DIR/$f" ] || die "missing tools/nura/$f"
done
# R23 P1-5: the touch GUI binary is a required image input, but the public
# source export intentionally omits it.  Fail early with an actionable message
# (and allow NETREC_GUI_BIN to point at an externally built binary).
if [ -n "${NETREC_GUI_BIN:-}" ]; then
    GUI_SOURCE="NETREC_GUI_BIN"
else
    GUI_SOURCE="tools/nura/netrec-gui"
fi
if [ ! -x "$GUI_BIN" ]; then
    die "touch GUI binary missing or not executable: $GUI_BIN
  The public source export intentionally omits the prebuilt aarch64 binary.
  Build it with:  cd gui && ./build.sh aarch64    (output: gui/bin/netrec-gui-aarch64)
  then copy it to tools/nura/netrec-gui, or set NETREC_GUI_BIN=<path> to an
  existing aarch64 static netrec-gui binary."
fi
msg "  gui   = $GUI_BIN ($GUI_SOURCE)"
# GUI v3 web console (netrec-web): binary + static frontend.  Like the touch
# GUI binary, the aarch64 service binary is omitted from the public export.
if [ -n "${NETREC_WEB_BIN:-}" ]; then
    WEB_SOURCE="NETREC_WEB_BIN"
else
    WEB_SOURCE="tools/nura/netrec-web-aarch64"
fi
if [ ! -x "$WEB_BIN" ]; then
    die "web console binary missing or not executable: $WEB_BIN
  Build it with:  PATH=gui/vendor/toolchain/bin:\$PATH make -C tools/nura/netrec-web TARGET=aarch64
  (output: tools/nura/netrec-web/build/netrec-web-aarch64)
  then copy it to tools/nura/netrec-web-aarch64, or set NETREC_WEB_BIN=<path>."
fi
if [ ! -f "$WEB_STATIC_DIR/index.html" ]; then
    die "web console static assets missing: $WEB_STATIC_DIR/index.html
  The GUI v3 frontend lives in tools/nura/netrec-web/static/ (or set
  NETREC_WEB_STATIC_DIR=<dir>)."
fi
msg "  web   = $WEB_BIN ($WEB_SOURCE)"
msg "  webui = $WEB_STATIC_DIR ($(find "$WEB_STATIC_DIR" -type f | wc -l) files)"
for c in python3 tar gzip cpio find sort xz depmod qemu-aarch64-static; do
    need_cmd "$c"
done
mkdir -p "$OUT" "$WORK" "$CACHE/apk"

# ---------------------------------------------------------------------------
# 1. inputs: kernel/firmware/pmOS apks
# ---------------------------------------------------------------------------
msg "== step 1/10: locate package inputs"
KERNEL_APK=$(find_or_fetch "$KERNEL_APK_NAME" \
    "$SRC/pmrepo/apk/fast/$KERNEL_APK_NAME" "$SRC/pmrepo/apk/$KERNEL_APK_NAME" \
    "$CACHE/apk/$KERNEL_APK_NAME") || die "cannot find $KERNEL_APK_NAME"
FW_APK=$(find_or_fetch "$FW_APK_NAME" \
    "$SRC/pmrepo/apk/fast/$FW_APK_NAME" "$SRC/pmrepo/apk/$FW_APK_NAME" \
    "$CACHE/apk/$FW_APK_NAME") || die "cannot find $FW_APK_NAME"
PDMAPPER_APK=$(find_or_fetch "$PDMAPPER_APK_NAME" \
    "$SRC/pmrepo/apk/v2606/$PDMAPPER_APK_NAME" "$SRC/pmrepo/apk/$PDMAPPER_APK_NAME" \
    "$CACHE/apk/$PDMAPPER_APK_NAME") || die "cannot find $PDMAPPER_APK_NAME"
QCOMDIAG_APK=$(find_or_fetch "$QCOMDIAG_APK_NAME" \
    "$SRC/pmrepo/apk/v2606/$QCOMDIAG_APK_NAME" "$SRC/pmrepo/apk/$QCOMDIAG_APK_NAME" \
    "$CACHE/apk/$QCOMDIAG_APK_NAME") || die "cannot find $QCOMDIAG_APK_NAME"
APK_STATIC=""
for cand in "$SRC/pmrepo/apk/apkstatic/sbin/apk.static" "$CACHE/apk/apkstatic/sbin/apk.static"; do
    [ -x "$cand" ] && { APK_STATIC=$cand; break; }
done
ok "kernel apk : $KERNEL_APK ($(fsize "$KERNEL_APK") B)"
ok "firmware   : $FW_APK ($(fsize "$FW_APK") B)"
ok "pd-mapper  : $PDMAPPER_APK"
ok "qcom-diag  : $QCOMDIAG_APK"
[ -n "$APK_STATIC" ] && ok "apk.static : $APK_STATIC" \
    || warn "apk.static not cached; it will be fetched for the first rootfs build"

# ---------------------------------------------------------------------------
# 2. extract kernel + firmware
# ---------------------------------------------------------------------------
msg "== step 2/10: extract kernel, DTB, modules, small firmware"
rm -rf "$EXTRACT"
mkdir -p "$EXTRACT/kernel" "$EXTRACT/fw"
KERNEL_DIR="$EXTRACT/kernel"
tar -xzf "$KERNEL_APK" -C "$KERNEL_DIR" "$VMLINUZ_REL" "$DTB_REL" lib/modules 2>/dev/null \
    || die "kernel apk extraction failed"
[ -f "$KERNEL_DIR/$VMLINUZ_REL" ] || die "kernel apk has no $VMLINUZ_REL"
[ -f "$KERNEL_DIR/$DTB_REL" ] || die "kernel apk has no $DTB_REL"
[ "$(fsize "$KERNEL_DIR/$DTB_REL")" -eq "$DTB_SIZE" ] \
    || die "unexpected sagit DTB size $(fsize "$KERNEL_DIR/$DTB_REL") != $DTB_SIZE"
[ "$(head -c4 "$KERNEL_DIR/$DTB_REL" | od -An -tx1 | tr -d ' \n')" = "d00dfeed" ] \
    || die "sagit DTB magic is not d00dfeed"
[ "$(head -c2 "$KERNEL_DIR/$VMLINUZ_REL" | od -An -tx1 | tr -d ' \n')" = "1f8b" ] \
    || die "vmlinuz is not gzip"

# ---------------------------------------------------------------------------
# 2b. Patch the DTB reserved-memory layout to the Xiaomi downstream addresses.
#     The upstream msm8998.dtsi defaults are MTP addresses; Xiaomi-signed MPSS
#     firmware must be loaded at 0x8d000000 (not 0x8cc00000) or the Q6 boots
#     but never signals ready ("q6v5-mss: start timed out").  Same-size reg
#     edits, verified by re-parsing the FDT.
msg "== step 2b/10: patch DTB reserved-memory to Xiaomi downstream addresses"
python3 "$NURA_DIR/patch-dtb-reserved.py" "$KERNEL_DIR/$DTB_REL" "$KERNEL_DIR/dtb-patched.dtb" \
    | tee "$WORK/dtb-reserved-patch.txt" || die "DTB reserved-memory patch failed"
cp -f "$KERNEL_DIR/dtb-patched.dtb" "$KERNEL_DIR/$DTB_REL"
[ "$(fsize "$KERNEL_DIR/$DTB_REL")" -eq "$DTB_SIZE" ] \
    || die "patched DTB changed size"
[ "$(head -c4 "$KERNEL_DIR/$DTB_REL" | od -An -tx1 | tr -d ' \n')" = "d00dfeed" ] \
    || die "patched DTB magic is not d00dfeed"
ok "DTB reserved-memory patched (see $WORK/dtb-reserved-patch.txt)"
[ -d "$KERNEL_DIR/$MODULE_REL" ] || die "module tree $MODULE_REL missing from apk"
MODCOUNT=$(find "$KERNEL_DIR/$MODULE_REL" -name '*.ko.xz' | wc -l)
[ "$MODCOUNT" -ge 200 ] || die "only $MODCOUNT modules found, expected ~269"
KVER=$(gzip -dc "$KERNEL_DIR/$VMLINUZ_REL" | strings | grep -m1 'Linux version' || true)
[ -n "$KVER" ] || warn "could not read kernel version string"
ok "vmlinuz $(fsize "$KERNEL_DIR/$VMLINUZ_REL") B, dtb $DTB_SIZE B, $MODCOUNT modules"
ok "kernel: $KVER"

# Firmware policy: the image is firmware-free for the modem/IPA/Q6 stack.
# mba.mbn / wlanmdsp.mbn / modemuw.jsn / modem.bNN are staged at boot from the
# stock modem partition (/dev/sde41, vfat /firmware) -- see netrec-fw.sh.
# Only the tiny ath10k WCN3990 board/api files stay in the image: they are
# mainline board-2.bin/firmware-5.bin format and have no stock-partition
# equivalent (stock ships bdwlan.bin).
FW_MEMBERS=(
    "lib/firmware/ath10k/WCN3990/hw1.0/board-2.bin"
    "lib/firmware/ath10k/WCN3990/hw1.0/firmware-5.bin"
)
tar -xzf "$FW_APK" -C "$EXTRACT/fw" "${FW_MEMBERS[@]}" 2>/dev/null \
    || die "firmware apk extraction failed"
for m in "${FW_MEMBERS[@]}"; do
    [ -f "$EXTRACT/fw/$m" ] || die "firmware apk missing member: $m"
done
FW_BYTES=$(du -sb "$EXTRACT/fw/lib/firmware" | cut -f1)
ok "small firmware staged: $FW_BYTES B (ath10k WCN3990 board/api only; modem fw stays on stock partition)"

# ---------------------------------------------------------------------------
# 3. userland rootfs (cached snapshot or apk.static install)
# ---------------------------------------------------------------------------
SNAPSHOT="$CACHE/rootfs-base-alpine324-aarch64.tar.gz"
msg "== step 3/10: assemble Alpine aarch64 userland"
rm -rf "$ROOT"; mkdir -p "$ROOT"
if [ -s "$SNAPSHOT" ] && [ "$REBUILD_ROOTFS" -eq 0 ]; then
    msg "using cached rootfs snapshot: $SNAPSHOT ($(fsize "$SNAPSHOT") B)"
    tar -xzf "$SNAPSHOT" -C "$ROOT" || die "rootfs snapshot extraction failed"
else
    if [ -z "$APK_STATIC" ]; then
        APKTOOLS_APK="$CACHE/apk/apk-tools-static-3.0.12-r0.apk"
        download "$APK_MIRROR_MAIN/aarch64/apk-tools-static-3.0.12-r0.apk" "$APKTOOLS_APK" \
            || die "cannot fetch apk-tools-static"
        mkdir -p "$CACHE/apk/apkstatic"
        tar -xzf "$APKTOOLS_APK" -C "$CACHE/apk/apkstatic" sbin/apk.static 2>/dev/null \
            || die "cannot extract apk.static"
        APK_STATIC="$CACHE/apk/apkstatic/sbin/apk.static"
        chmod +x "$APK_STATIC"
    fi
    msg "apk.static via qemu-aarch64-static (repos: aliyun alpine v3.24 main+community)"
    set +e
    qemu-aarch64-static "$APK_STATIC" --usermode --root "$ROOT" --initdb \
        --arch aarch64 --allow-untrusted --no-scripts \
        --repository "$APK_MIRROR_MAIN" --repository "$APK_MIRROR_COMM" \
        add $APK_PACKAGES 2>&1 | tee "$WORK/apk-install.log" | tail -n 8
    APKRC=${PIPESTATUS[0]}
    set -e
    [ -x "$ROOT/bin/busybox.static" ] || die "apk install failed (no /bin/busybox.static)"
    [ -x "$ROOT/sbin/wpa_supplicant" ] || die "apk install failed (no wpa_supplicant)"
    ok "Alpine userland installed (apk rc=$APKRC, $(du -sb "$ROOT" | cut -f1) B)"

    for apk in "$PDMAPPER_APK" "$QCOMDIAG_APK"; do
        tar -xzf "$apk" -C "$ROOT" --exclude='.PKGINFO' --exclude='.SIGN*' 2>/dev/null \
            || die "failed to extract $apk"
    done
    [ -x "$ROOT/usr/bin/pd-mapper" ] || die "pd-mapper binary missing"
    [ -x "$ROOT/usr/bin/diag-router" ] || die "diag-router binary missing"

    # prune package-manager state / unneeded extras
    rm -rf "$ROOT/var/cache/apk" "$ROOT/lib/apk" "$ROOT/etc/apk" "$ROOT/var/lib/apk" \
           "$ROOT/var/cache" "$ROOT/usr/share" "$ROOT/usr/lib/engines-3" \
           "$ROOT/usr/lib/ossl-modules" "$ROOT/etc/logrotate.d" "$ROOT/etc/udhcpc"
    rm -f "$ROOT/sbin/eapol_test" "$ROOT/sbin/wpa_passphrase"

    # busybox applet symlinks in /bin; kmod keeps its /sbin binaries (PATH order
    # /bin:/sbin means we must not shadow modprobe/insmod/...)
    qemu-aarch64-static -L "$ROOT" "$ROOT/bin/busybox.static" --list \
        > "$WORK/busybox-applets.txt" 2>/dev/null || die "cannot list busybox applets"
    APPS=0; SKIPPED=0
    while IFS= read -r app; do
        [ -n "$app" ] || continue
        case "$app" in
            modprobe|insmod|rmmod|lsmod|depmod|modinfo|busybox) SKIPPED=$((SKIPPED+1)); continue ;;
        esac
        [ -e "$ROOT/bin/$app" ] && { SKIPPED=$((SKIPPED+1)); continue; }
        ln -sf busybox.static "$ROOT/bin/$app"
        APPS=$((APPS+1))
    done < "$WORK/busybox-applets.txt"
    ln -sf busybox.static "$ROOT/bin/sh"
    ok "busybox applet links: $APPS created, $SKIPPED skipped"

    if [ "$REPRO" -eq 1 ]; then
        msg "caching userland snapshot: $SNAPSHOT"
        tar -czf "$SNAPSHOT.part" -C "$ROOT" . && mv "$SNAPSHOT.part" "$SNAPSHOT"
        ok "rootfs snapshot cached ($(fsize "$SNAPSHOT") B)"
    fi
fi
[ -x "$ROOT/bin/busybox.static" ] || die "rootfs has no busybox.static"
[ -x "$ROOT/bin/kmod" ] || die "rootfs has no kmod"
BB_LINKS=$(ls "$ROOT/bin" | wc -l)

# ---------------------------------------------------------------------------
# 4. kernel modules + host depmod
# ---------------------------------------------------------------------------
msg "== step 4/10: install kernel modules + depmod"
mkdir -p "$ROOT/lib/modules"
rm -rf "$ROOT/lib/modules/6.0.0"
cp -a "$KERNEL_DIR/$MODULE_REL" "$ROOT/lib/modules/"
[ -d "$ROOT/lib/modules/6.0.0" ] || die "module copy failed"
depmod -b "$ROOT" 6.0.0 2> "$WORK/depmod.log" || die "host depmod failed"
[ -s "$ROOT/lib/modules/6.0.0/modules.dep" ] || die "depmod produced no modules.dep"
DEPLINES=$(wc -l < "$ROOT/lib/modules/6.0.0/modules.dep")
grep -q 'qcom_q6v5_mss.ko.xz' "$ROOT/lib/modules/6.0.0/modules.dep" \
    || die "qcom_q6v5_mss missing from modules.dep"
MOD_BYTES=$(du -sb "$ROOT/lib/modules/6.0.0" | cut -f1)
ok "modules: $MODCOUNT .ko.xz, $MOD_BYTES B installed, modules.dep $DEPLINES entries"

# ---------------------------------------------------------------------------
# 5. firmware (small only)
# ---------------------------------------------------------------------------
msg "== step 5/10: install small firmware (large modem fw stays on device)"
mkdir -p "$ROOT/lib/firmware"
tar -C "$EXTRACT/fw/lib/firmware" -cf - . \
    | tar -C "$ROOT/lib/firmware" -xf - || die "firmware copy failed"
for f in ath10k/WCN3990/hw1.0/board-2.bin ath10k/WCN3990/hw1.0/firmware-5.bin; do
    [ -f "$ROOT/lib/firmware/$f" ] || die "firmware missing in rootfs: $f"
done
ok "firmware in image: $(du -sb "$ROOT/lib/firmware" | cut -f1) B (modem.mbn NOT included)"

# ---------------------------------------------------------------------------
# 6. scripts, config, /etc, ssh authorized_keys
# ---------------------------------------------------------------------------
msg "== step 6/10: install initramfs scripts + config + authorized_keys"
install -D -m 0755 "$NURA_DIR/init" "$ROOT/init"
mkdir -p "$ROOT/etc/netrec" "$ROOT/sbin"
for f in netrec-common.sh netrec-devs.sh netrec-fw.sh netrec-net.sh netrec-ssh.sh netrec-wifi.sh netrec-watchdog.sh; do
    install -m 0755 "$NURA_DIR/$f" "$ROOT/etc/netrec/$f"
done
install -m 0644 "$NURA_DIR/etc/netrec/netrec.conf" "$ROOT/etc/netrec/netrec.conf"
install -m 0644 "$NURA_DIR/etc/netrec/wpa_supplicant.conf" "$ROOT/etc/netrec/wpa_supplicant.conf"
install -m 0755 "$NURA_DIR/netrec-ctl" "$ROOT/sbin/netrec-ctl"
# --- touch GUI (R14): aarch64 static binary + launcher + netrec-ctl bridge ---
install -D -m 0755 "$GUI_BIN" "$ROOT/usr/bin/netrec-gui"
install -D -m 0755 "$NURA_DIR/netrec-gui.sh" "$ROOT/usr/share/netrec/netrec-gui.sh"
install -D -m 0755 "$NURA_DIR/gui-netrec-ctl.sh" "$ROOT/usr/share/netrec/netrec-ctl.sh"
# --- web console (GUI v3): aarch64 static HTTP service + static frontend ---
install -D -m 0755 "$WEB_BIN" "$ROOT/usr/bin/netrec-web"
mkdir -p "$ROOT/usr/share/netrec-web"
cp -a "$WEB_STATIC_DIR/." "$ROOT/usr/share/netrec-web/"
chmod -R u+rwX,go+rX "$ROOT/usr/share/netrec-web"
install -d "$ROOT/images"
install -m 0644 "$NURA_DIR/etc/profile" "$ROOT/etc/profile"

printf 'root:x:0:0:root:/root:/bin/sh\n' > "$ROOT/etc/passwd"
printf 'root:x:0:\n' > "$ROOT/etc/group"
# R19/R23: no fixed build-time password is shipped.  netrec-ssh.sh sets a
# sha512-crypt hash of this boot's random 6-digit code in /etc/shadow at boot;
# a '*' placeholder also disables password login if that setup ever fails.
printf 'root:*:0:0:99999:7:::\n' > "$ROOT/etc/shadow"
chmod 0600 "$ROOT/etc/shadow"
printf 'netrec\n' > "$ROOT/etc/hostname"
printf 'nameserver 192.168.2.1\n' > "$ROOT/etc/resolv.conf"
cat > "$ROOT/etc/motd" <<'EOF'
Nura netrec recovery (Xiaomi Mi 6 / sagit, msm8998 mainline 6.0)
 netrec-ctl status|log|dmesg|retry-net|reboot-android
 log: /cache/nura-netrec.log   dmesg: /cache/nura-dmesg.log
EOF

# R23 P1-6: always creates root/.ssh/authorized_keys (empty 0600 when no key).
install_authorized_keys
printf 'export PATH=/bin:/sbin:/usr/bin:/usr/sbin\n' > "$ROOT/root/.profile"
ok "init scripts/config installed (per-boot random 6-digit SSH code; optional authorized_keys)"

# ---------------------------------------------------------------------------
# 7. static gates before packing
# ---------------------------------------------------------------------------
msg "== step 7/10: static gates (shell syntax, py_compile, ELF deps, firmware symlinks)"
# R23 P2: shell syntax gate for every shipped script, with the host sh and the
# image's own busybox ash (qemu-aarch64-static).  A POSIX/bashism regression
# such as the old ${NETREC_SSH_PORTS// / or } fails the build here.
_shell_scripts=()
while IFS= read -r _sf; do
    [ -n "$_sf" ] && _shell_scripts+=("$_sf")
done < <(collect_shell_scripts)
[ "${#_shell_scripts[@]}" -gt 0 ] || die "shell syntax gate: no scripts collected"
check_shell_syntax "${_shell_scripts[@]}" || die "shell syntax gate failed"
ok "shell syntax: ${#_shell_scripts[@]} scripts parse with host sh + image busybox ash"
# Python syntax gate for the host-side helpers used during the build.
mkdir -p "$WORK/pycache"
PYTHONPYCACHEPREFIX="$WORK/pycache" python3 -m py_compile \
    "$BOOTIMG" "$NURA_DIR/check-rootfs.py" "$NURA_DIR/patch-dtb-reserved.py" \
    "$NURA_DIR/fw-mdt-audit.py" \
    || die "python syntax gate failed (py_compile)"
rm -rf "$WORK/pycache" 2>/dev/null || true
ok "python syntax: py_compile OK (bootimg.py + 3 nura python tools)"
python3 "$NURA_DIR/check-rootfs.py" "$ROOT" | tee "$WORK/check-rootfs.txt"
grep -q 'check-rootfs: OK' "$WORK/check-rootfs.txt" \
    || die "ELF dependency audit failed (see $WORK/check-rootfs.txt)"
FW_LINKS=$(find "$ROOT/lib/firmware" -type l | wc -l)
[ "$FW_LINKS" -eq 0 ] || die "$FW_LINKS firmware symlinks inside image (must be real files)"
[ -x "$ROOT/bin/busybox.static" ] || die "/bin/busybox.static missing"
[ -x "$ROOT/init" ] || die "/init missing or not executable"
head -n1 "$ROOT/init" | grep -qx '#!/bin/sh' || die "/init has no #!/bin/sh shebang"
[ -x "$ROOT/usr/bin/netrec-gui" ] || die "touch GUI binary missing"
[ -x "$ROOT/usr/share/netrec/netrec-gui.sh" ] || die "GUI launcher missing"
[ -x "$ROOT/usr/share/netrec/netrec-ctl.sh" ] || die "GUI netrec-ctl bridge missing"
[ -x "$ROOT/usr/bin/netrec-web" ] || die "web console binary missing"
[ -f "$ROOT/usr/share/netrec-web/index.html" ] || die "web console static index missing"
ok "static gates passed (shell syntax, py_compile, ELF deps, touch GUI, web console)"

# ---------------------------------------------------------------------------
# 8. cpio.gz ramdisk
# ---------------------------------------------------------------------------
msg "== step 8/10: build ramdisk cpio.gz"
if [ "$REPRO" -eq 1 ]; then
    find "$ROOT" -type f -exec touch -d '2026-12-13T00:00:00Z' {} + 2>/dev/null || true
    find "$ROOT" -type d -exec touch -d '2026-12-13T00:00:00Z' {} + 2>/dev/null || true
    find "$ROOT" -type l -exec touch -h -d '2026-12-13T00:00:00Z' {} + 2>/dev/null || true
fi
( cd "$ROOT" && find . -mindepth 1 | LC_ALL=C sort | cpio -o -H newc --owner=0:0 --quiet --reproducible ) \
    > "$RAMDISK_CPIO" 2> "$WORK/cpio.log" || die "cpio failed"
gzip -9n -c "$RAMDISK_CPIO" > "$RAMDISK_GZ"
CPIO_FILES=$(wc -l < <(cpio -it --quiet < "$RAMDISK_CPIO"))
CPIO_BYTES=$(fsize "$RAMDISK_CPIO")
RAMDISK_BYTES=$(fsize "$RAMDISK_GZ")
cpio -it --quiet < "$RAMDISK_CPIO" > "$WORK/ramdisk-files.txt"
ok "ramdisk: $CPIO_FILES entries, cpio $CPIO_BYTES B -> gzip $RAMDISK_BYTES B"

for req in ./init ./bin/busybox.static ./bin/sh ./sbin/wpa_supplicant \
           ./usr/sbin/dropbear ./usr/bin/rmtfs ./usr/bin/tqftpserv \
           ./usr/bin/pd-mapper ./usr/bin/diag-router ./usr/bin/qrtr-lookup \
           ./lib/modules/6.0.0/modules.dep \
           ./lib/firmware/ath10k/WCN3990/hw1.0/board-2.bin \
           ./etc/netrec/netrec.conf ./etc/netrec/wpa_supplicant.conf \
           ./etc/netrec/netrec-ssh.sh ./etc/netrec/netrec-wifi.sh ./etc/netrec/netrec-watchdog.sh ./sbin/netrec-ctl \
           ./usr/bin/netrec-gui ./usr/bin/netrec-web ./usr/share/netrec-web/index.html \
           ./root/.ssh/authorized_keys; do
    grep -qxF "${req#./}" "$WORK/ramdisk-files.txt" \
        || die "ramdisk is missing required file: $req"
done
ok "required initramfs contents present"

# ---------------------------------------------------------------------------
# 9. kernel blob + boot image
# ---------------------------------------------------------------------------
msg "== step 9/10: pack bootimg v0 recovery image"
cat "$KERNEL_DIR/$VMLINUZ_REL" "$KERNEL_DIR/$DTB_REL" > "$KERNEL_BLOB"
KERNEL_BYTES=$(fsize "$KERNEL_BLOB")
[ "$KERNEL_BYTES" -eq "$(( $(fsize "$KERNEL_DIR/$VMLINUZ_REL") + DTB_SIZE ))" ] \
    || die "kernel+dtb concatenation size mismatch"
rm -f "$IMAGE"
python3 "$BOOTIMG" repack \
    --kernel "$KERNEL_BLOB" --ramdisk "$RAMDISK_GZ" \
    --header-version 0 --pagesize "$PAGE_SIZE" \
    --base-addr 0x0 --kernel-offset "$OFF_KERNEL" \
    --ramdisk-offset "$OFF_RAMDISK" --tags-offset "$OFF_TAGS" \
    --second-addr "$ADDR_SECOND" \
    --os-version "$OS_VERSION" --name "nura-netrec" \
    --cmdline "$CMDLINE" \
    --partition-size "$PART_SIZE" \
    -o "$IMAGE" || die "bootimg repack failed"
IMAGE_SIZE=$(fsize "$IMAGE")
[ "$IMAGE_SIZE" -le "$PART_SIZE" ] || die "image $IMAGE_SIZE > partition $PART_SIZE"
[ "$((PART_SIZE - IMAGE_SIZE))" -ge "$MARGIN_MIN" ] \
    || die "image leaves <2 MiB margin in recovery partition ($IMAGE_SIZE of $PART_SIZE)"
ok "image: $IMAGE_SIZE B of $PART_SIZE (margin $(( (PART_SIZE - IMAGE_SIZE) / 1024 )) KiB)"

# ---------------------------------------------------------------------------
# 10. verify image + write report
# ---------------------------------------------------------------------------
msg "== step 10/10: static verification of the packed image"
rm -rf "$VERIFY"; mkdir -p "$VERIFY"
python3 "$BOOTIMG" info "$IMAGE" | tee "$OUT/netrec-nura.info.txt" >/dev/null
python3 "$BOOTIMG" unpack "$IMAGE" -o "$VERIFY" >/dev/null || die "cannot re-unpack image"

cmp -s "$VERIFY/kernel" "$KERNEL_BLOB" || die "kernel section mismatch after repack"
DTB_MAGIC=$(tail -c "$DTB_SIZE" "$VERIFY/kernel" | head -c 4 | od -An -tx1 | tr -d ' \n' 2>/dev/null || true)
[ "$DTB_MAGIC" = "d00dfeed" ] || die "appended DTB magic missing in kernel section (got $DTB_MAGIC)"
cmp -s <(tail -c "$DTB_SIZE" "$VERIFY/kernel") "$KERNEL_DIR/$DTB_REL" \
    || die "appended DTB differs from the apk DTB"

cmp -s "$VERIFY/ramdisk" "$RAMDISK_GZ" || die "ramdisk section mismatch after repack"
gzip -t "$VERIFY/ramdisk" || die "image ramdisk is not valid gzip"
gzip -dc "$VERIFY/ramdisk" > "$WORK/verify-ramdisk.cpio"
cmp -s "$WORK/verify-ramdisk.cpio" "$RAMDISK_CPIO" || die "ramdisk cpio differs"
grep -qxF 'init' < <(cpio -it --quiet < "$WORK/verify-ramdisk.cpio") \
    || die "image ramdisk has no /init"

IMG_MD5=$(md5 "$IMAGE")
IMG_SHA256=$(sha "$IMAGE")
printf '%s  %s\n' "$IMG_MD5" "$(basename "$IMAGE")" > "$OUT/netrec-nura.img.md5"
printf '%s  %s\n' "$IMG_SHA256" "$(basename "$IMAGE")" > "$OUT/netrec-nura.img.sha256"
cp -f "$RAMDISK_GZ" "$OUT/netrec-nura.ramdisk.cpio.gz"
cp -f "$WORK/ramdisk-files.txt" "$OUT/netrec-nura.contents.txt"
ok "image re-parsed: kernel/dt b round-trip OK, ramdisk gzip+cpio OK"

# optional: audit stock modem split firmware against the runtime plan
MODEM_AUDIT="skipped (no --modem-img)"
if [ -n "$MODEM_IMG" ]; then
    [ -s "$MODEM_IMG" ] || die "--modem-img not found: $MODEM_IMG"
    need_cmd 7z
    msg "modem firmware split audit: $MODEM_IMG"
    AOUT="$WORK/modem-audit"; rm -rf "$AOUT"; mkdir -p "$AOUT"
    7z e -y -o"$AOUT" "$MODEM_IMG" 'image/modem.mdt' 'image/modem.b*' >/dev/null 2>&1 || true
    [ -f "$AOUT/modem.mdt" ] || die "cannot extract modem.mdt from $MODEM_IMG"
    python3 "$NURA_DIR/fw-mdt-audit.py" "$AOUT/modem.mdt" --stock-dir "$AOUT" \
        | tee "$OUT/netrec-nura.mdt-audit.txt"
    grep -q 'mismatches: 0' "$OUT/netrec-nura.mdt-audit.txt" \
        || die "modem split audit reported mismatches"
    MODEM_AUDIT="OK: modem.mdt (8.4 KiB, split) + modem.bNN segments present, sizes match"
fi

# ---- build report ---------------------------------------------------------
# R23 P1-7: compute git metadata safely (no pipefail/`wc || echo` surprise,
# optional git) and let write_build_report() generate the JSON.
GIT_REV=$(git_rev_safe)
GIT_DIRTY=$(git_dirty_count_safe)
WATCHDOG_TIMEOUT=$(read_netrec_timeout "$NURA_DIR/etc/netrec/netrec.conf")
export KERNEL_VMLINUZ="$KERNEL_DIR/$VMLINUZ_REL"
export KERNEL_DTB="$KERNEL_DIR/$DTB_REL"
export KERNEL_DTB_SIZE_FIXED="$DTB_SIZE"
write_build_report

echo
ok "IMAGE READY: $IMAGE"
ok "  size   : $IMAGE_SIZE B ($((IMAGE_SIZE / 1024 / 1024)) MiB), partition $((PART_SIZE / 1024 / 1024)) MiB, margin $(( (PART_SIZE - IMAGE_SIZE) / 1024 )) KiB"
ok "  md5    : $IMG_MD5"
ok "  sha256 : $IMG_SHA256"
ok "  report : $REPORT"
ok "  info   : $OUT/netrec-nura.info.txt"
ok "  ramdisk: $OUT/netrec-nura.ramdisk.cpio.gz ($RAMDISK_BYTES B)"
ok "  version: $VERSION  ($(date -u +%Y-%m-%dT%H:%M:%SZ))"
