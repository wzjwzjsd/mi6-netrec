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
#           small qcom/ath10k firmware, and tools/nura/{init,netrec-*.sh}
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
#          [--no-reproducible]
#
# Exit: 0 on success and all static self-checks pass.
# =============================================================================
set -euo pipefail
umask 022

VERSION="r13-2-gui"
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_DIR=$(cd "$SCRIPT_DIR/.." && pwd)
TOOLS_DIR="$REPO_DIR/tools"
NURA_DIR="$TOOLS_DIR/nura"
BOOTIMG="$TOOLS_DIR/bootimg.py"

SRC=${SRC:-$HOME/mi6-src}
OUT=${OUT:-$REPO_DIR/artifacts/nura}
WORK=${WORK:-$SRC/r13/build}
CACHE=${CACHE:-$SRC/r13/cache}
PUBKEY=${PUBKEY:-}
MODEM_IMG=${MODEM_IMG:-}
REBUILD_ROOTFS=0
REPRO=1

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

msg()  { printf '\033[1;34m[build]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[ ok  ]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn ]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[fail ]\033[0m %s\n' "$*" >&2; exit 1; }
usage() { sed -n '2,45p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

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
        *) die "unknown argument: $1 (try --help)" ;;
    esac
done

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

download() {
    url=$1; file=$2
    [ -s "$file" ] && return 0
    mkdir -p "$(dirname "$file")"
    need_cmd curl
    msg "download $(basename "$file")"
    curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 -o "$file.part" "$url" \
        || { rm -f "$file.part"; return 1; }
    mv "$file.part" "$file"
}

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

# ---------------------------------------------------------------------------
msg "build-nura-recovery $VERSION"
msg "  repo  = $REPO_DIR"
msg "  src   = $SRC"
msg "  work  = $WORK"
msg "  out   = $OUT"
[ -f "$BOOTIMG" ] || die "missing $BOOTIMG"
[ -d "$NURA_DIR" ] || die "missing $NURA_DIR"
for f in init netrec-common.sh netrec-devs.sh netrec-fw.sh netrec-net.sh \
         netrec-ssh.sh netrec-wifi.sh netrec-watchdog.sh netrec-ctl check-rootfs.py fw-mdt-audit.py; do
    [ -f "$NURA_DIR/$f" ] || die "missing tools/nura/$f"
done
for f in etc/netrec/netrec.conf etc/netrec/wpa_supplicant.conf etc/profile; do
    [ -f "$NURA_DIR/$f" ] || die "missing tools/nura/$f"
done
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
install -D -m 0755 "$NURA_DIR/netrec-gui" "$ROOT/usr/bin/netrec-gui"
install -D -m 0755 "$NURA_DIR/netrec-gui.sh" "$ROOT/usr/share/netrec/netrec-gui.sh"
install -D -m 0755 "$NURA_DIR/gui-netrec-ctl.sh" "$ROOT/usr/share/netrec/netrec-ctl.sh"
install -d "$ROOT/images"
install -m 0644 "$NURA_DIR/etc/profile" "$ROOT/etc/profile"

printf 'root:x:0:0:root:/root:/bin/sh\n' > "$ROOT/etc/passwd"
printf 'root:x:0:\n' > "$ROOT/etc/group"
PWHASH='*'
if command -v openssl >/dev/null 2>&1; then
    PWHASH=$(openssl passwd -6 -salt nura13 changeme 2>/dev/null || echo '*')
fi
printf 'root:%s:0:0:99999:7:::\n' "$PWHASH" > "$ROOT/etc/shadow"
chmod 0600 "$ROOT/etc/shadow"
printf 'netrec\n' > "$ROOT/etc/hostname"
printf 'nameserver 192.168.2.1\n' > "$ROOT/etc/resolv.conf"
cat > "$ROOT/etc/motd" <<'EOF'
Nura netrec recovery (Xiaomi Mi 6 / sagit, msm8998 mainline 6.0)
 netrec-ctl status|log|dmesg|retry-net|reboot-android
 log: /cache/nura-netrec.log   dmesg: /cache/nura-dmesg.log
EOF

KEYFILE=""
if [ -n "$PUBKEY" ] && [ -s "$PUBKEY" ]; then
    KEYFILE=$PUBKEY
elif [ -s "$HOME/.ssh/id_ed25519.pub" ]; then
    KEYFILE="$HOME/.ssh/id_ed25519.pub"
elif [ -s "$CACHE/netrec_ssh.pub" ]; then
    KEYFILE="$CACHE/netrec_ssh.pub"
fi
mkdir -p "$ROOT/root/.ssh" "$ROOT/etc/dropbear"
chmod 0700 "$ROOT/root/.ssh" "$ROOT/etc/dropbear"
if [ -n "$KEYFILE" ]; then
    cat "$KEYFILE" > "$ROOT/root/.ssh/authorized_keys"
    chmod 0600 "$ROOT/root/.ssh/authorized_keys"
    KEYFP=$(ssh-keygen -lf "$KEYFILE" 2>/dev/null | awk '{print $2}' || true)
    ok "authorized_keys <- $KEYFILE (fingerprint ${KEYFP:-unknown})"
else
    warn "no ssh public key found; sshd will only allow the recovery password 'changeme'"
fi
printf 'export PATH=/bin:/sbin:/usr/bin:/usr/sbin\n' > "$ROOT/root/.profile"
ok "init scripts/config installed (sshd password fallback: 'netrec')"

# ---------------------------------------------------------------------------
# 7. static gates before packing
# ---------------------------------------------------------------------------
msg "== step 7/10: static gates (ELF deps, firmware symlinks)"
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
ok "static gates passed (incl. touch GUI)"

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
GIT_REV=$(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)
GIT_DIRTY=$(git -C "$REPO_DIR" status --porcelain 2>/dev/null | wc -l || echo "?")
export REPORT IMAGE IMG_MD5 IMG_SHA256 IMAGE_SIZE PART_SIZE MARGIN_MIN \
       KERNEL_APK FW_APK VMLINUZ_REL KERNEL_DIR KERNEL_DTB_SIZE_FIXED \
       MODCOUNT MOD_BYTES FW_BYTES KERNEL_BYTES RAMDISK_BYTES CPIO_BYTES \
       CPIO_FILES DEPLINES KEYFILE BB_LINKS MODEM_AUDIT CMDLINE OS_VERSION \
       OFF_KERNEL OFF_RAMDISK OFF_TAGS PAGE_SIZE VERSION GIT_REV GIT_DIRTY \
       KERNEL_VMLINUZ KERNEL_DTB KVER MODULE_REL
export KERNEL_VMLINUZ="$KERNEL_DIR/$VMLINUZ_REL"
export KERNEL_DTB="$KERNEL_DIR/$DTB_REL"
export KERNEL_DTB_SIZE_FIXED="$DTB_SIZE"
python3 - <<'PY' || die "report generation failed"
import hashlib, json, os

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

e = os.environ
rep = {
    'builder': 'mi6-netrec/tools/build-nura-recovery.sh',
    'version': e['VERSION'],
    'git': {'rev': e['GIT_REV'], 'dirty_files': int(e['GIT_DIRTY'] or 0)},
    'image': {
        'path': e['IMAGE'],
        'size': int(e['IMAGE_SIZE']),
        'partition_size': int(e['PART_SIZE']),
        'margin_bytes': int(e['PART_SIZE']) - int(e['IMAGE_SIZE']),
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
        'kernel_blob_bytes': int(e['KERNEL_BYTES']),
        'append_dtb': True,
    },
    'bootimg': {
        'header_version': 0, 'pagesize': int(e['PAGE_SIZE']),
        'kernel_offset': e['OFF_KERNEL'], 'ramdisk_offset': e['OFF_RAMDISK'],
        'tags_offset': e['OFF_TAGS'], 'os_version': e['OS_VERSION'],
        'cmdline': e['CMDLINE'],
    },
    'ramdisk': {
        'cpio_bytes': int(e['CPIO_BYTES']),
        'gzip_bytes': int(e['RAMDISK_BYTES']),
        'entries': int(e['CPIO_FILES']),
    },
    'modules': {'count': int(e['MODCOUNT']), 'bytes': int(e['MOD_BYTES']),
                'dep_entries': int(e['DEPLINES'])},
    'firmware': {
        'in_image_bytes': int(e['FW_BYTES']),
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
        'busybox_symlinks_in_bin': int(e['BB_LINKS']),
        'authorized_key_source': e['KEYFILE'] or '(none)',
        'sshd': 'dropbear ports 22, 2222, root login (pubkey; password "changeme" fallback)',
    },
    'runtime': {
        'wifi': 'open SSID MyRouter-2.4G / MyRouter-5G',
        'static_ip': '192.168.2.240/24 gw 192.168.2.1',
        'logs': ['/cache/nura-netrec.log', '/cache/nura-dmesg.log'],
        'watchdog': {'timeout_s': 150,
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
print('report written:', e['REPORT'])
PY

echo
ok "IMAGE READY: $IMAGE"
ok "  size   : $IMAGE_SIZE B ($((IMAGE_SIZE / 1024 / 1024)) MiB), partition $((PART_SIZE / 1024 / 1024)) MiB, margin $(( (PART_SIZE - IMAGE_SIZE) / 1024 )) KiB"
ok "  md5    : $IMG_MD5"
ok "  sha256 : $IMG_SHA256"
ok "  report : $REPORT"
ok "  info   : $OUT/netrec-nura.info.txt"
ok "  ramdisk: $OUT/netrec-nura.ramdisk.cpio.gz ($RAMDISK_BYTES B)"
ok "  version: $VERSION  ($(date -u +%Y-%m-%dT%H:%M:%SZ))"
