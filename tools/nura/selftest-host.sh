#!/bin/bash
# selftest-host.sh — host-side unit tests for the Nura netrec recovery scripts
# and the packed image.  No device, no root, no loop mounts.
#
#   tools/nura/selftest-host.sh [--image FILE] [--rootfs DIR] [--keep]
#
# Tests
#   1. shell syntax of every shipped script with the *shipped* busybox.static
#      (extracted from the image ramdisk, run under qemu-aarch64-static)
#   2. partition discovery (netrec-devs.sh) against a synthetic sysfs that
#      mirrors the real sagit GPT sizes (misc/cache/persist/recovery/module)
#   3. rmtfs /dev/disk/by-partlabel derivation (fsg/fsc/modemst1/modemst2)
#   4. Android BCB read/write/clear on a fake 4 MiB misc image
#   5. the packed image: bootimg header, gzip/cpio ramdisk, required files,
#      symlink targets inside the ramdisk, authorized_keys, /init shebang
#
# Exit 0 = all tests passed.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_DIR=$(cd "$SCRIPT_DIR/../.." && pwd)
IMAGE="$REPO_DIR/artifacts/nura/netrec-nura.img"
KEEP=0
while [ $# -gt 0 ]; do
    case "$1" in
        --image) IMAGE=$2; shift 2 ;;
        --keep) KEEP=1; shift ;;
        -h|--help) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown arg: $1" >&2; exit 2 ;;
    esac
done

T=$(mktemp -d /tmp/netrec-selftest.XXXXXX 2>/dev/null || {
    T="$HOME/netrec-selftest.$$"; mkdir -p "$T"; })
trap '[ "$KEEP" = 1 ] || rm -rf "$T"' EXIT

PASS=0; FAIL=0
t() {  # t <name> <cmd...>
    local name=$1; shift
    if "$@" >"$T/out" 2>"$T/err"; then
        PASS=$((PASS+1)); printf '  \033[1;32mPASS\033[0m %s\n' "$name"
    else
        FAIL=$((FAIL+1)); printf '  \033[1;31mFAIL\033[0m %s\n' "$name"
        sed 's/^/        /' "$T/out" "$T/err" 2>/dev/null | head -n 20
    fi
}
want_eq() { [ "$1" = "$2" ]; }
want_file() { [ -f "$1" ]; }
want_no_file() { [ ! -e "$1" ]; }

echo "== 0. prerequisites"
command -v qemu-aarch64-static >/dev/null || { echo "qemu-aarch64-static missing"; exit 2; }
command -v python3 >/dev/null || exit 2
[ -f "$IMAGE" ] || { echo "image not found: $IMAGE (build it first)"; exit 2; }
echo "   image: $IMAGE ($(stat -c%s "$IMAGE") B, md5 $(md5sum "$IMAGE" | cut -d' ' -f1))"

echo "== 1. extract shipped busybox + ramdisk from the image"
mkdir -p "$T/img"
python3 "$REPO_DIR/tools/bootimg.py" unpack "$IMAGE" -o "$T/img" >/dev/null
gzip -dc "$T/img/ramdisk" | ( cd "$T" && cpio -id --quiet 2>/dev/null ) || true
BB="$T/bin/busybox.static"
t "shipped busybox.static extracted" want_file "$BB"
[ -x "$BB" ] || chmod +x "$BB"
BBVER=$(qemu-aarch64-static "$BB" --help 2>&1 | head -1 || true)
echo "   busybox: $BBVER"

echo "== 2. shell syntax with the shipped busybox"
for f in init netrec-common.sh netrec-devs.sh netrec-fw.sh netrec-net.sh \
         netrec-watchdog.sh netrec-ctl; do
    src="$T/$f"
    [ -f "$src" ] || src="$T/sbin/$f"
    [ -f "$src" ] || src="$T/etc/netrec/$f"
    [ -f "$src" ] || { FAIL=$((FAIL+1)); echo "  FAIL  syntax $f (file not in ramdisk)"; continue; }
    t "syntax $f" qemu-aarch64-static "$BB" sh -n "$src"
done

echo "== 3. partition discovery against synthetic sagit sysfs"
SYS="$T/sys/class/block"; DEV="$T/dev"
mkdir -p "$SYS" "$DEV"
mkpart() { mkdir -p "$SYS/$1"; echo "$2" > "$SYS/$1/size"; }
# sizes in 512-byte sectors, from the R12 GPT backup of the real device:
mkpart sda1 16        # switch          (decoy 8 KiB)
mkpart sda9 8192      # misc            4 MiB
mkpart sda14 131072   # persist         64 MiB
mkpart sda15 131072   # recovery        64 MiB
mkpart sda16 524288   # cache           256 MiB (unique size)
mkpart sde34 16384    # fsg             8 MiB
mkpart sde40 131072   # boot            64 MiB
mkpart sde41 393216   # modem           192 MiB (unique size)
mkpart sdf1 16        # fsc             8 KiB (decoy on same LUN as modemst1/2)
mkpart sdf4 16384     # modemst1
mkpart sdf5 16384     # modemst2
for n in sda sdb sde sdf; do mkdir -p "$SYS/$n"; done

cat > "$T/devs-test.sh" <<EOF
set -e
NETREC_SYS_BLOCK=$SYS
NETREC_DEV_DIR=$DEV
NETREC_ETC=$T/no-such-dir
. "$SCRIPT_DIR/netrec-common.sh"
. "$SCRIPT_DIR/netrec-devs.sh"
echo "cache=\$(first_unique_by_size 524288)"
echo "misc=\$(find_misc /dev/sda16)"
echo "modem=\$(first_unique_by_size 393216)"
setup_rmtfs_partlabels /dev/sde41 >/dev/null
for l in fsg fsc modemst1 modemst2; do
    printf '%s=%s\n' "\$l" "\$(readlink "$DEV/disk/by-partlabel/\$l" 2>/dev/null)"
done
EOF
bash "$T/devs-test.sh" >"$T/devs.out" 2>&1 || true
grep -E '^(cache|misc|modem|fsg|fsc|modemst1|modemst2)=' "$T/devs.out" || true
t "cache discovered (sda16)" want_eq "$(sed -n 's/^cache=//p' "$T/devs.out")" "sda16"
t "misc discovered ($DEV/sda9, same LUN as cache)" want_eq "$(sed -n 's/^misc=//p' "$T/devs.out")" "$DEV/sda9"
t "modem discovered (sde41)" want_eq "$(sed -n 's/^modem=//p' "$T/devs.out")" "sde41"
t "rmtfs fsg -> sde34" want_eq "$(sed -n 's/^fsg=//p' "$T/devs.out")" "../../sde34"
t "rmtfs modemst1 -> sdf4" want_eq "$(sed -n 's/^modemst1=//p' "$T/devs.out")" "../../sdf4"
t "rmtfs modemst2 -> sdf5" want_eq "$(sed -n 's/^modemst2=//p' "$T/devs.out")" "../../sdf5"
t "rmtfs fsc -> sdf1" want_eq "$(sed -n 's/^fsc=//p' "$T/devs.out")" "../../sdf1"

echo "== 4. Android BCB helpers on a fake 4 MiB misc partition"
MISC="$T/misc.img"
dd if=/dev/zero of="$MISC" bs=1M count=4 status=none
cat > "$T/bcb-test.sh" <<EOF
set -e
NETREC_ETC=$T/no-such-dir
. "$SCRIPT_DIR/netrec-common.sh"
write_bcb "$MISC" "boot-recovery"
printf 'after-set=%s\n' "\$(read_bcb "$MISC")"
write_bcb "$MISC" ""
printf 'after-clear=[%s]\n' "\$(read_bcb "$MISC")"
EOF
bash "$T/bcb-test.sh" >"$T/bcb.out" 2>&1 || true
t "write_bcb sets boot-recovery" want_eq "$(sed -n 's/^after-set=//p' "$T/bcb.out")" "boot-recovery"
t "write_bcb clears BCB" want_eq "$(sed -n 's/^after-clear=\[\(.*\)\]$/\1/p' "$T/bcb.out")" ""
MISC_NONZERO=$(dd if="$MISC" bs=4096 skip=1 count=1 status=none | tr -d '\000' | wc -c)
t "misc tail bytes untouched (only first 4 KiB written)" want_eq "$MISC_NONZERO" "0"

echo "== 5. packed image checks"
t "bootimg magic ANDROID!" bash -c "head -c8 '$IMAGE' | grep -q 'ANDROID!'"
t "kernel section gzip" bash -c "head -c2 '$T/img/kernel' | od -An -tx1 | tr -d ' \n' | grep -qx 1f8b"
t "appended sagit DTB magic" bash -c \
    "tail -c 74714 '$T/img/kernel' | head -c4 | od -An -tx1 | tr -d ' \n' | grep -qx d00dfeed"
t "ramdisk gzip valid" bash -c "gzip -t '$T/img/ramdisk'"
for req in init bin/busybox.static bin/sh sbin/wpa_supplicant usr/sbin/dropbear \
           usr/bin/rmtfs usr/bin/tqftpserv usr/bin/pd-mapper usr/bin/diag-router \
           lib/modules/6.0.0/modules.dep etc/netrec/netrec.conf \
           etc/netrec/netrec-watchdog.sh sbin/netrec-ctl \
           usr/bin/netrec-web usr/share/netrec-web/index.html \
           lib/firmware/ath10k/WCN3990/hw1.0/board-2.bin; do
    [ -e "$T/$req" ] && PASS=$((PASS+1)) && printf '  \033[1;32mPASS\033[0m ramdisk has %s\n' "$req" \
        || { FAIL=$((FAIL+1)); printf '  \033[1;31mFAIL\033[0m ramdisk missing %s\n' "$req"; }
done
t "web console binary executable" bash -c "[ -x '$T/usr/bin/netrec-web' ]"
t "web frontend static index present" bash -c "[ -s '$T/usr/share/netrec-web/index.html' ]"
t "/init shebang" bash -c "head -n1 '$T/init' | grep -qx '#!/bin/sh'"
t "/init executable bit" bash -c "[ -x '$T/init' ]"
t "/bin/sh resolves inside ramdisk" bash -c "[ -e '$T/bin/sh' ]"
t "authorized_keys present (may be empty: keyless build)" bash -c "[ -f '$T/root/.ssh/authorized_keys' ]"
t "modem.mbn absent from image (firmware-free)" want_no_file "$T/lib/firmware/qcom/msm8998/xiaomi/modem.mbn"
t "mba.mbn absent from image (firmware-free)" want_no_file "$T/lib/firmware/qcom/msm8998/xiaomi/mba.mbn"
t "wlanmdsp.mbn absent from image (firmware-free)" want_no_file "$T/lib/firmware/qcom/msm8998/xiaomi/wlanmdsp.mbn"
t "modemuw.jsn absent from image (firmware-free)" want_no_file "$T/lib/firmware/qcom/msm8998/xiaomi/modemuw.jsn"
t "ipa_fws.mbn absent from image (IPA blacklisted)" want_no_file "$T/lib/firmware/qcom/msm8998/xiaomi/ipa_fws.mbn"
t "no absolute symlink escapes in ramdisk" bash -c \
    "! find '$T' -path '$T/img' -prune -o -type l -lname '/*' -print | grep -q ."
t "no firmware symlinks in image" bash -c "[ \$(find '$T/lib/firmware' -type l | wc -l) -eq 0 ]"
t "watchdog references misc fallback /dev/sda9" bash -c \
    "grep -q 'sda9' '$REPO_DIR/tools/nura/etc/netrec/netrec.conf'"
t "grub-free: image <= partition size" bash -c "[ $(stat -c%s "$IMAGE") -le 67108864 ]"

echo
echo "== result: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
