#!/bin/sh
# test-ctl-v3.sh — host-side tests for GUI v3 ctl extensions
# (shared operation lock, status, image-check/delete, flash verify/snapshot,
#  backup cache/stream, restore, ui-prefs, logs/dmesg, lock-busy entries).
#
#   sh tools/nura/tests/test-ctl-v3.sh
#
# Never touches real /dev, /proc, /sys, /cache or reboots the host.
set -u

TESTS_DIR=$(cd "$(dirname "$0")" && pwd)
NURA_DIR=$(cd "$TESTS_DIR/.." && pwd)
REPO_DIR=$(cd "$NURA_DIR/../.." && pwd)
CTL="$NURA_DIR/gui-netrec-ctl.sh"
GUI_CTL="$REPO_DIR/gui/scripts/netrec-ctl.sh"
[ -f "$CTL" ] || { echo "test-ctl-v3: missing $CTL" >&2; exit 2; }

WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT INT TERM
FAKEBIN="$WORK/bin"
mkdir -p "$FAKEBIN"
for _c in sync ip ifconfig iw; do
    printf '#!/bin/sh\nexit 0\n' >"$FAKEBIN/$_c"
    chmod +x "$FAKEBIN/$_c"
done
cat >"$FAKEBIN/dmesg" <<'EOF'
#!/bin/sh
if [ -n "${FAKE_DMESG_FILE:-}" ] && [ -r "$FAKE_DMESG_FILE" ]; then
    cat "$FAKE_DMESG_FILE"
fi
exit 0
EOF
cat >"$FAKEBIN/reboot" <<'EOF'
#!/bin/sh
if [ -n "${NETREC_TEST_REBOOT_LOG:-}" ]; then
    printf '%s\n' "$*" >>"$NETREC_TEST_REBOOT_LOG"
fi
exit 0
EOF
chmod +x "$FAKEBIN/dmesg" "$FAKEBIN/reboot"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '     %s\n' "$2"; return 0; }
contains() { case "$1" in *"$2"*) ok "$3" ;; *) bad "$3" "missing: $2" ;; esac; }
not_contains() { case "$1" in *"$2"*) bad "$3" "unexpected: $2" ;; *) ok "$3" ;; esac; }
eq() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3" "got [$1] want [$2]"; fi; }
field() { printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -n 1; }
md5_of() { md5sum "$1" 2>/dev/null | cut -d' ' -f1; }

C_ROOT=""; C_RUN=""; C_CONF=""; C_WORK=""
mk_case() { # mk_case <name> [flash_dryrun]
    _n=$1
    _dry=${2:-1}
    C_WORK="$WORK/$_n"
    C_ROOT="$C_WORK/root"
    C_RUN="$C_WORK/run"
    C_CONF="$C_ROOT/etc/netrec/netrec.conf"
    rm -rf "$C_WORK"
    mkdir -p "$C_ROOT/etc/netrec" "$C_ROOT/dev" "$C_ROOT/images" \
             "$C_ROOT/cache/images" "$C_ROOT/cache/backups" "$C_RUN" "$C_ROOT/tmp"
    head -c 262144 /dev/zero >"$C_ROOT/dev/sda15"
    cat >"$C_CONF" <<EOF
MODE=recovery
TARGET_PART=recovery
TARGET_PART_DEV=$C_ROOT/dev/sda15
FLASH_DRYRUN=$_dry
IMAGES_DIRS="/cache/images /images"
ROLLBACK_IMG="/cache/recovery-orig.img"
BACKUP_DIR="/cache/backups"
UI_CONF="/cache/netrec-ui.conf"
SSH_PORT=22
SSH_PORTS="22 2222"
WEB_PORT=8080
ADB_PORT=5555
PREFLASH_SNAPSHOT=1
STREAM_TTL=300
VERSION="3.0-test"
BUILD="2026-12-17-test"
GIT_HASH="abc123"
GUI_VERSION="3.0-test"
EOF
}

ctl() { (
    export NETREC_ROOT="$C_ROOT" NETREC_RUN="$C_RUN" NETREC_CONF="$C_CONF"
    export NETREC_DEVS_FILE="$C_ROOT/no-devs"
    export NETREC_SYS_BLOCK="$C_ROOT/no-sys"
    export NETREC_MISC_FALLBACK="/nonexistent/misc"
    export PATH="$FAKEBIN:/usr/bin:/bin"
    export FAKE_DMESG_FILE="${FAKE_DMESG_FILE:-}"
    export NETREC_TEST_REBOOT_LOG="${NETREC_TEST_REBOOT_LOG:-}"
    export NETREC_OWNER="${NETREC_OWNER:-}"
    export NETREC_LOCK_OWNER="${NETREC_LOCK_OWNER:-}"
    export NETREC_STREAM_TTL="${NETREC_STREAM_TTL:-}"
    export NETREC_PREFLASH_SNAPSHOT="${NETREC_PREFLASH_SNAPSHOT:-}"
    export NETREC_CACHE_FREE_OVERRIDE="${NETREC_CACHE_FREE_OVERRIDE:-}"
    exec sh "$CTL" "$@"
) }

mk_zeros() { head -c "$2" /dev/zero >"$1"; }
mk_random() { head -c "$2" /dev/urandom >"$1"; }

mk_bootimg() { # path [kernel] [ramdisk] [page] [hdr_ver]
    _bi_path=$1; _bi_k=${2:-4096}; _bi_r=${3:-4096}; _bi_pg=${4:-4096}; _bi_hv=${5:-0}
    _bi_total=$(( _bi_pg + ((_bi_k + _bi_pg - 1) / _bi_pg * _bi_pg) + ((_bi_r + _bi_pg - 1) / _bi_pg * _bi_pg) ))
    python3 - "$_bi_path" "$_bi_total" "$_bi_k" "$_bi_r" "$_bi_pg" "$_bi_hv" <<'PY'
import struct, sys
path = sys.argv[1]
total = int(sys.argv[2])
k, r, pg, hv = (int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5]), int(sys.argv[6]))
hdr = b'ANDROID!' + struct.pack('<10I', k, 0, r, 0, 0, 0, 0, pg, hv, 0)
with open(path, 'wb') as f:
    f.write(hdr)
    f.write(b'\0' * (total - len(hdr)))
PY
}

wait_file() { # wait_file <path> <substring> [tries]
    _wf_f=$1; _wf_p=$2; _wf_t=${3:-500}; _wf_i=0
    while [ "$_wf_i" -lt "$_wf_t" ]; do
        if [ -f "$_wf_f" ] && grep -qF -- "$_wf_p" "$_wf_f" 2>/dev/null; then
            return 0
        fi
        sleep 0.02 2>/dev/null || sleep 1
        _wf_i=$((_wf_i + 1))
    done
    return 1
}
wait_lock_free() {
    _wl_i=0
    while [ -d "$C_RUN/lock.d" ] && [ "$_wl_i" -lt 250 ]; do
        sleep 0.02 2>/dev/null || sleep 1
        _wl_i=$((_wl_i + 1))
    done
    [ ! -d "$C_RUN/lock.d" ]
}
put_lock() { # put_lock <owner> <op> <opid> <pid> [image] [target] [message]
    mkdir -p "$C_RUN/lock.d"
    {
        printf 'owner=%s\n' "$1"
        printf 'op=%s\n' "$2"
        printf 'opid=%s\n' "$3"
        printf 'pid=%s\n' "$4"
        printf 'start=%s\n' "$(date +%s 2>/dev/null || echo 1)"
        printf 'image=%s\n' "${5:-}"
        printf 'target=%s\n' "${6:-}"
        printf 'message=%s\n' "${7:-}"
    } >"$C_RUN/lock.d/info"
}

# ===========================================================================
# 1) lock: stale cleanup + cross-command lock-busy
# ===========================================================================
mk_case stale_lock
mk_zeros "$C_ROOT/images/a.img" 4096
deadpid=$(sh -c 'echo $$')
put_lock web flash op-stale "$deadpid" a.img recovery "stale"
out=$(ctl image-delete a.img 2>&1); rc=$?
eq "$rc" "0" "stale lock: image-delete succeeds after stale cleanup"
contains "$out" "ok=1" "stale lock: image-delete ok=1"
[ ! -f "$C_ROOT/images/a.img" ] && ok "stale lock: image removed" || bad "stale lock: image not removed"
[ ! -d "$C_RUN/lock.d" ] && ok "stale lock: lock.d cleaned" || bad "stale lock: lock.d remains"

mk_case lock_busy 1
mk_bootimg "$C_ROOT/images/ok.img"
mk_zeros "$C_ROOT/cache/backups/boot-x.img" 4096
mk_zeros "$C_ROOT/cache/backups/recovery-r.img" 4096
mk_zeros "$C_ROOT/dev/bootdev" 4096
mk_zeros "$C_ROOT/dev/recdev" 8192
cat >>"$C_CONF" <<EOF
BOOT_PART_DEV=$C_ROOT/dev/bootdev
RECOVERY_PART_DEV=$C_ROOT/dev/recdev
EOF
put_lock web flash op-live "$$" ok.img recovery "正在刷写 recovery"

out=$(ctl image-delete ok.img 2>&1); rc=$?
eq "$rc" "1" "lock-busy image-delete: rc=1"
contains "$out" "error=lock-busy" "lock-busy image-delete: error token"
contains "$out" "owner=web" "lock-busy image-delete: owner"
contains "$out" "op=flash" "lock-busy image-delete: op"
contains "$out" "message=网页端正在执行刷写操作" "lock-busy image-delete: message"
[ -f "$C_ROOT/images/ok.img" ] && ok "lock-busy image-delete: file kept" || bad "lock-busy image-delete: file deleted"

out=$(ctl backup-delete boot-x.img 2>&1); rc=$?
eq "$rc" "1" "lock-busy backup-delete: rc=1"
contains "$out" "error=lock-busy" "lock-busy backup-delete: error token"
contains "$out" "owner=web" "lock-busy backup-delete: owner"
[ -f "$C_ROOT/cache/backups/boot-x.img" ] && ok "lock-busy backup-delete: backup kept" || bad "lock-busy backup-delete: backup deleted"

out=$(ctl wifi-connect HomeNet-5G WPA2 secret 2>&1); rc=$?
eq "$rc" "1" "lock-busy wifi-connect: rc=1"
contains "$out" "wifi-connect|fail|error=lock-busy|owner=web|op=flash|message=网页端正在执行刷写操作" \
    "lock-busy wifi-connect: legacy pipe format"
contains "$(cat "$C_RUN/wifi.state" 2>/dev/null)" "error=lock-busy" "lock-busy wifi-connect: wifi.state"

out=$(ctl wifi-disconnect 2>&1); rc=$?
eq "$rc" "1" "lock-busy wifi-disconnect: rc=1"
contains "$out" "wifi-disconnect|fail|error=lock-busy|owner=web|op=flash" "lock-busy wifi-disconnect: pipe format"

rm -f "$C_WORK/reboot.log"
out=$(NETREC_TEST_REBOOT_LOG="$C_WORK/reboot.log" ctl reboot recovery 2>&1); rc=$?
eq "$rc" "1" "lock-busy reboot: rc=1"
contains "$out" "error=lock-busy" "lock-busy reboot: error token"
contains "$out" "owner=web" "lock-busy reboot: owner"
contains "$out" "op=flash" "lock-busy reboot: op"
[ ! -f "$C_WORK/reboot.log" ] && ok "lock-busy reboot: reboot not executed" || bad "lock-busy reboot: reboot ran"

out=$(ctl flash-start ok.img recovery dryrun=1 2>&1); rc=$?
eq "$rc" "1" "lock-busy flash-start: rc=1"
contains "$out" "error=lock-busy" "lock-busy flash-start: error token"
contains "$out" "owner=web" "lock-busy flash-start: owner"

out=$(ctl backup-start boot dest=cache name=boot-x.img 2>&1); rc=$?
eq "$rc" "1" "lock-busy backup-start: rc=1"
contains "$out" "error=lock-busy" "lock-busy backup-start: error token"

out=$(ctl restore-start recovery-r.img recovery confirm=1 2>&1); rc=$?
eq "$rc" "1" "lock-busy restore-start: rc=1"
contains "$out" "error=lock-busy" "lock-busy restore-start: error token"

out=$(ctl status 2>&1)
contains "$out" "lock=flash" "lock-busy status: lock=flash"
contains "$out" "lock_owner=web" "lock-busy status: lock_owner=web"
contains "$out" "lock_op=flash" "lock-busy status: lock_op=flash"
contains "$out" "lock_opid=op-live" "lock-busy status: lock_opid"
rm -rf "$C_RUN/lock.d"

# ===========================================================================
# 2) status: ssh_ports/web_port/cache_free/stock backup/version/lock fields
# ===========================================================================
mk_case status
mkdir -p "$C_ROOT/proc/net"
cat >"$C_ROOT/proc/net/tcp" <<'EOF'
  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
   0: 0100007F:08AE 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 1
   1: 0100007F:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 1
EOF
mk_zeros "$C_ROOT/cache/backups/recovery-orig.img" 4096
mk_zeros "$C_ROOT/images/s1.img" 2048
stock_md5=$(md5_of "$C_ROOT/cache/backups/recovery-orig.img")
out=$(NETREC_CACHE_FREE_OVERRIDE=314159 ctl status 2>&1); rc=$?
eq "$rc" "0" "status: exits 0"
contains "$out" "ssh_ports=22 2222" "status: ssh_ports lists both ports"
contains "$out" "ssh_up=1" "status: ssh_up=1 when 2222 is listening"
contains "$out" "web_up=1" "status: web_up=1 when 8080 is listening"
contains "$out" "web_port=8080" "status: web_port=8080"
contains "$out" "adb_port=5555" "status: ctl keeps adb_port compatibility"
contains "$out" "cache_free=314159" "status: cache_free numeric override"
contains "$out" "backup_dir=/cache/backups" "status: backup_dir"
contains "$out" "stock_backup=1" "status: stock_backup=1"
contains "$out" "stock_backup_name=recovery-orig.img" "status: stock_backup_name"
contains "$out" "stock_backup_md5=$stock_md5" "status: stock_backup_md5"
contains "$out" "stock_backup_source=cache" "status: stock_backup_source=cache"
contains "$out" "images_count=1" "status: images_count"
contains "$out" "backups_count=1" "status: backups_count"
contains "$out" "version=3.0-test" "status: version"
contains "$out" "build=2026-12-17-test" "status: build"
contains "$out" "git=abc123" "status: git hash"
contains "$out" "gui_version=3.0-test" "status: gui_version"
contains "$out" "lock=idle" "status: lock=idle"
contains "$out" "lock_owner=" "status: lock_owner empty when idle"
contains "$out" "target_part=recovery" "status: target_part"
rm -f "$C_ROOT/cache/backups/recovery-orig.img"
rm -f "$C_ROOT/proc/net/tcp"

out=$(ctl status 2>&1)
contains "$out" "ssh_up=0" "status: ssh_up=0 when no listeners"
contains "$out" "web_up=0" "status: web_up=0 when no listeners"
contains "$out" "stock_backup=0" "status: stock_backup=0 without stock image"
contains "$out" "stock_backup_source=" "status: stock_backup_source empty"
contains "$out" "backups_count=0" "status: backups_count=0 after removal"

# legacy /images/recovery-orig.img -> source=ram
mk_zeros "$C_ROOT/images/recovery-orig.img" 2048
out=$(ctl status 2>&1)
contains "$out" "stock_backup=1" "status: legacy stock detected"
contains "$out" "stock_backup_source=ram" "status: legacy stock source=ram"

out=$(ctl version 2>&1)
contains "$out" "version=3.0-test" "version: version key"
contains "$out" "build=2026-12-17-test" "version: build key"
contains "$out" "git=abc123" "version: git key"

# ===========================================================================
# 3) image-check
# ===========================================================================
mk_case image_check
mk_zeros "$C_ROOT/dev/bootdev" 262144
mk_zeros "$C_ROOT/dev/recdev" 1048576
mk_zeros "$C_ROOT/dev/sysdev" 2097152
cat >>"$C_CONF" <<EOF
BOOT_PART_DEV=$C_ROOT/dev/bootdev
RECOVERY_PART_DEV=$C_ROOT/dev/recdev
SYSTEM_PART_DEV=$C_ROOT/dev/sysdev
EOF
mk_bootimg "$C_ROOT/images/valid.img"
mk_zeros "$C_ROOT/images/bad.img" 12288
mk_zeros "$C_ROOT/images/empty.img" 0
mk_zeros "$C_ROOT/images/huge.img" 3145728
mk_zeros "$C_ROOT/images/sys.img" 524288

vmd5=$(md5_of "$C_ROOT/images/valid.img")
out=$(ctl image-check valid.img recovery 2>&1); rc=$?
eq "$rc" "0" "image-check valid recovery: rc=0"
contains "$out" "ok=1" "image-check valid recovery: ok=1"
contains "$out" "name=valid.img" "image-check: name"
contains "$out" "size=12288" "image-check: size"
contains "$out" "md5=$vmd5" "image-check: md5"
contains "$out" "target=recovery" "image-check: target"
contains "$out" "part_size=1048576" "image-check: part_size"
contains "$out" "part_dev=$C_ROOT/dev/recdev" "image-check: part_dev"
contains "$out" "bootimg=1" "image-check: valid bootimg=1"
contains "$out" "risk=low" "image-check: recovery risk=low"
contains "$out" "error=" "image-check: error empty"

out=$(ctl image-check valid.img boot 2>&1); rc=$?
eq "$rc" "0" "image-check valid boot: rc=0"
contains "$out" "bootimg=1" "image-check boot: bootimg=1"
contains "$out" "risk=mid" "image-check boot: risk=mid"

out=$(ctl image-check valid.img system 2>&1); rc=$?
eq "$rc" "0" "image-check valid system: rc=0"
contains "$out" "bootimg=na" "image-check system: bootimg=na"
contains "$out" "risk=high" "image-check system: risk=high"

out=$(ctl image-check sys.img system 2>&1); rc=$?
eq "$rc" "0" "image-check system ignores bootimg header"
contains "$out" "ok=1" "image-check system non-bootimg: ok=1"
contains "$out" "bootimg=na" "image-check system non-bootimg: bootimg=na"

out=$(ctl image-check bad.img recovery 2>&1); rc=$?
eq "$rc" "1" "image-check bad bootimg: rc=1"
contains "$out" "ok=0" "image-check bad bootimg: ok=0"
contains "$out" "bootimg=0" "image-check bad bootimg: bootimg=0"
contains "$out" "error=bad-bootimg" "image-check bad bootimg: error token"

out=$(ctl image-check empty.img recovery 2>&1); rc=$?
eq "$rc" "1" "image-check empty: rc=1"
contains "$out" "error=empty" "image-check empty: error=empty"

out=$(ctl image-check huge.img recovery 2>&1); rc=$?
eq "$rc" "1" "image-check huge: rc=1"
contains "$out" "error=too-large" "image-check huge: error=too-large"

out=$(ctl image-check missing.img recovery 2>&1); rc=$?
eq "$rc" "1" "image-check missing: rc=1"
contains "$out" "error=not-found" "image-check missing: error=not-found"

out=$(ctl image-check valid.img modem 2>&1); rc=$?
eq "$rc" "1" "image-check bad target: rc=1"
contains "$out" "error=bad-target" "image-check bad target: error=bad-target"

out=$(ctl image-check /etc/passwd recovery 2>&1); rc=$?
eq "$rc" "1" "image-check path outside dirs: rc=1"
contains "$out" "error=bad-name" "image-check path outside dirs: error=bad-name"
rm -f "$C_ROOT/dev/bootdev"
out=$(ctl image-check valid.img boot 2>&1); rc=$?
eq "$rc" "1" "image-check missing part dev: rc=1"
contains "$out" "error=no-partition" "image-check missing part dev: error=no-partition"

# ===========================================================================
# 4) image-delete whitelist/basename + both image dirs
# ===========================================================================
mk_case image_delete
mk_zeros "$C_ROOT/images/a.img" 2048
mk_zeros "$C_ROOT/cache/images/b.img" 2048
out=$(ctl image-delete a.img 2>&1); rc=$?
eq "$rc" "0" "image-delete /images: rc=0"
contains "$out" "ok=1" "image-delete /images: ok=1"
[ ! -f "$C_ROOT/images/a.img" ] && ok "image-delete /images: removed" || bad "image-delete /images: still exists"
out=$(ctl image-delete b.img 2>&1); rc=$?
eq "$rc" "0" "image-delete /cache/images: rc=0"
[ ! -f "$C_ROOT/cache/images/b.img" ] && ok "image-delete /cache/images: removed" || bad "image-delete /cache/images: still exists"
out=$(ctl image-delete ../etc/passwd 2>&1); rc=$?
eq "$rc" "1" "image-delete traversal: rc=1"
contains "$out" "error=bad-name" "image-delete traversal: bad-name"
out=$(ctl image-delete nope.img 2>&1); rc=$?
eq "$rc" "1" "image-delete missing: rc=1"
contains "$out" "error=not-found" "image-delete missing: not-found"

# ===========================================================================
# 5) flash: dry-run, real+confirm+snapshot, system danger_ack, verify-failed,
#    snapshot space/disable, real cancel, legacy call compatibility
# ===========================================================================
mk_case flash_dry 1
mk_bootimg "$C_ROOT/images/recovery-ok.img"
head -c 262144 /dev/zero >"$C_ROOT/dev/sda15"
printf 'KEEP-THIS-TARGET' | dd of="$C_ROOT/dev/sda15" conv=notrunc 2>/dev/null
out=$(ctl flash-start recovery-ok.img 2>&1); rc=$?
eq "$rc" "0" "flash dry-run (legacy 1-arg): rc=0"
wait_file "$C_RUN/flash.state" "message=试运行完成（未写入设备）" 400 \
    && ok "flash dry-run: reaches done message" || bad "flash dry-run: no done message"
wait_lock_free && ok "flash dry-run: lock released" || bad "flash dry-run: lock held"
st=$(cat "$C_RUN/flash.state" 2>/dev/null)
contains "$st" "state=done" "flash dry-run: state=done"
contains "$st" "dryrun=1" "flash dry-run: dryrun=1"
contains "$st" "simulated=1" "flash dry-run: simulated=1"
contains "$st" "percent=100" "flash dry-run: percent=100"
contains "$st" "target=recovery" "flash dry-run: default target recovery"
eq "$(head -c 17 "$C_ROOT/dev/sda15")" "KEEP-THIS-TARGET" "flash dry-run: target untouched"
[ -z "$(ls "$C_ROOT/cache/backups"/preflash-* 2>/dev/null)" ] \
    && ok "flash dry-run: no preflash snapshot" || bad "flash dry-run: unexpected snapshot"

mk_case flash_real 0
mk_bootimg "$C_ROOT/images/recovery-ok.img"
mk_random "$C_ROOT/dev/recdev" 262144
cat >>"$C_CONF" <<EOF
RECOVERY_PART_DEV=$C_ROOT/dev/recdev
EOF
orig_md5=$(md5_of "$C_ROOT/dev/recdev")
img_md5=$(md5_of "$C_ROOT/images/recovery-ok.img")
out=$(ctl flash-start recovery-ok.img recovery dryrun=0 confirm=1 owner=web 2>&1); rc=$?
eq "$rc" "0" "flash real: rc=0 with confirm=1"
wait_file "$C_RUN/flash.state" "state=done" 500 \
    && ok "flash real: reaches done" || bad "flash real: no done state"
wait_lock_free && ok "flash real: lock released" || bad "flash real: lock held"
st=$(cat "$C_RUN/flash.state" 2>/dev/null)
contains "$st" "state=done" "flash real: state=done"
contains "$st" "dryrun=0" "flash real: dryrun=0"
contains "$st" "simulated=0" "flash real: simulated=0"
contains "$st" "percent=100" "flash real: percent=100"
contains "$st" "verify_md5=$img_md5" "flash real: verify_md5 matches image md5"
contains "$st" "image_md5=$img_md5" "flash real: image_md5 matches"
contains "$st" "owner=web" "flash real: owner preserved"
contains "$st" "message=写入完成（已回读校验）" "flash real: done message says verified"
snap=$(field "$st" snapshot)
case "$snap" in preflash-recovery-*.img) ok "flash real: snapshot field names preflash file" ;; *) bad "flash real: snapshot field" "got [$snap]" ;; esac
snap_path="$C_ROOT/cache/backups/$snap"
if [ -f "$snap_path" ]; then
    ok "flash real: preflash snapshot file exists"
    eq "$(md5_of "$snap_path")" "$orig_md5" "flash real: snapshot holds original partition bytes"
else
    bad "flash real: preflash snapshot file missing [$snap_path]"
fi
eq "$(head -c 12288 "$C_ROOT/dev/recdev" | md5sum | cut -d' ' -f1)" "$img_md5" \
    "flash real: target prefix equals image bytes"

mk_case flash_badboot 0
mk_zeros "$C_ROOT/images/bad.img" 12288
cat >>"$C_CONF" <<EOF
RECOVERY_PART_DEV=$C_ROOT/dev/sda15
EOF
out=$(ctl flash-start bad.img recovery confirm=1 2>&1); rc=$?
eq "$rc" "1" "flash real bad bootimg: rc=1"
contains "$(cat "$C_RUN/flash.state" 2>/dev/null)" "error=bad-bootimg" "flash real bad bootimg: state error=bad-bootimg"
[ ! -d "$C_RUN/lock.d" ] && ok "flash real bad bootimg: no lock left" || bad "flash real bad bootimg: lock left"

mk_case flash_sys 0
mk_zeros "$C_ROOT/images/sys.img" 4096
mk_zeros "$C_ROOT/dev/sysdev" 1048576
printf 'SYS-ORIG' | dd of="$C_ROOT/dev/sysdev" conv=notrunc 2>/dev/null
cat >>"$C_CONF" <<EOF
SYSTEM_PART_DEV=$C_ROOT/dev/sysdev
EOF
out=$(ctl flash-start sys.img system dryrun=0 confirm=1 2>&1); rc=$?
eq "$rc" "1" "flash system without danger_ack: rc=1"
contains "$out" "error=danger-ack-required" "flash system without danger_ack: output error"
contains "$(cat "$C_RUN/flash.state" 2>/dev/null)" "error=danger-ack-required" "flash system without danger_ack: state error"
eq "$(head -c 8 "$C_ROOT/dev/sysdev")" "SYS-ORIG" "flash system without danger_ack: target untouched"
out=$(ctl flash-start sys.img system dryrun=0 confirm=1 danger_ack=1 2>&1); rc=$?
eq "$rc" "0" "flash system with danger_ack: rc=0"
wait_file "$C_RUN/flash.state" "state=done" 500 \
    && ok "flash system with danger_ack: reaches done" || bad "flash system with danger_ack: no done"
wait_lock_free && ok "flash system: lock released" || bad "flash system: lock held"
st=$(cat "$C_RUN/flash.state" 2>/dev/null)
contains "$st" "state=done" "flash system with danger_ack: state=done"
contains "$st" "simulated=0" "flash system with danger_ack: simulated=0"
eq "$(md5_of "$C_ROOT/images/sys.img")" "$(head -c 4096 "$C_ROOT/dev/sysdev" | md5sum | cut -d' ' -f1)" \
    "flash system with danger_ack: target bytes match image"
[ -z "$(ls "$C_ROOT/cache/backups"/preflash-* 2>/dev/null)" ] \
    && ok "flash system: no preflash snapshot" || bad "flash system: unexpected snapshot"

mk_case flash_verify_fail 0
mk_bootimg "$C_ROOT/images/recovery-ok.img"
mk_zeros "$C_ROOT/dev/recdev" 262144
cat >>"$C_CONF" <<EOF
RECOVERY_PART_DEV=$C_ROOT/dev/recdev
EOF
p="$C_ROOT/images/recovery-ok.img"
sz=$(wc -c <"$p" | tr -d ' ')
mt=$(stat -c %Y "$p")
printf '%s|%s|%s|%s\n' "$p" "$sz" "$mt" "00000000000000000000000000000000" >"$C_RUN/md5.cache"
out=$(ctl flash-start recovery-ok.img recovery confirm=1 2>&1); rc=$?
eq "$rc" "0" "flash verify mismatch: start rc=0 (background write)"
wait_file "$C_RUN/flash.state" "error=verify-failed" 500 \
    && ok "flash verify mismatch: state error=verify-failed" || bad "flash verify mismatch: no verify-failed"
wait_lock_free && ok "flash verify mismatch: lock released" || bad "flash verify mismatch: lock held"
st=$(cat "$C_RUN/flash.state" 2>/dev/null)
contains "$st" "state=error" "flash verify mismatch: state=error"
contains "$st" "error=verify-failed" "flash verify mismatch: error token"
not_contains "$st" "state=done" "flash verify mismatch: never done"
[ -n "$(ls "$C_ROOT/cache/backups"/preflash-* 2>/dev/null)" ] \
    && ok "flash verify mismatch: preflash snapshot kept on failure" \
    || bad "flash verify mismatch: preflash snapshot missing"

mk_case flash_nosnap_space 0
mk_bootimg "$C_ROOT/images/recovery-ok.img"
mk_zeros "$C_ROOT/dev/recdev" 262144
cat >>"$C_CONF" <<EOF
RECOVERY_PART_DEV=$C_ROOT/dev/recdev
EOF
out=$(NETREC_CACHE_FREE_OVERRIDE=1000 ctl flash-start recovery-ok.img recovery confirm=1 2>&1); rc=$?
eq "$rc" "0" "flash snapshot insufficient space: start rc=0"
wait_file "$C_RUN/flash.state" "state=done" 500 \
    && ok "flash snapshot insufficient space: flash still succeeds" || bad "flash snapshot insufficient space: no done"
wait_lock_free || true
[ -z "$(ls "$C_ROOT/cache/backups"/preflash-* 2>/dev/null)" ] \
    && ok "flash snapshot insufficient space: snapshot skipped" || bad "flash snapshot insufficient space: snapshot created"
grep -q "preflash snapshot skipped" "$C_RUN/netrec-ctl.log" 2>/dev/null \
    && ok "flash snapshot insufficient space: logged skip" || bad "flash snapshot insufficient space: no log"

mk_case flash_snap_disabled 0
mk_bootimg "$C_ROOT/images/recovery-ok.img"
mk_zeros "$C_ROOT/dev/recdev" 262144
cat >>"$C_CONF" <<EOF
RECOVERY_PART_DEV=$C_ROOT/dev/recdev
EOF
out=$(NETREC_PREFLASH_SNAPSHOT=0 NETREC_CACHE_FREE_OVERRIDE=999999999 ctl flash-start recovery-ok.img recovery confirm=1 2>&1); rc=$?
eq "$rc" "0" "flash snapshot disabled: start rc=0"
wait_file "$C_RUN/flash.state" "state=done" 500 \
    && ok "flash snapshot disabled: done" || bad "flash snapshot disabled: no done"
wait_lock_free || true
[ -z "$(ls "$C_ROOT/cache/backups"/preflash-* 2>/dev/null)" ] \
    && ok "flash snapshot disabled: no snapshot" || bad "flash snapshot disabled: snapshot created"

mk_case flash_cancel 0
mk_bootimg "$C_ROOT/images/recovery-ok.img"
mkfifo "$C_ROOT/dev/recfifo"
cat >>"$C_CONF" <<EOF
RECOVERY_PART_DEV=$C_ROOT/dev/recfifo
PART_SIZE_OVERRIDE=12288
EOF
mk_zeros "$C_ROOT/images/other.img" 2048
out=$(NETREC_PREFLASH_SNAPSHOT=0 ctl flash-start recovery-ok.img recovery confirm=1 2>&1); rc=$?
eq "$rc" "0" "flash real cancel: start rc=0 on blocking fifo target"
wait_file "$C_RUN/flash.state" "state=running" 200 || true
wait_lock_free >/dev/null 2>&1 || true
[ -d "$C_RUN/lock.d" ] && ok "flash real cancel: lock held while running" || bad "flash real cancel: no lock"
out=$(ctl image-delete other.img 2>&1); rc=$?
eq "$rc" "1" "flash real cancel: image-delete blocked by live ctl lock"
contains "$out" "error=lock-busy" "flash real cancel: lock-busy from live operation"
contains "$out" "owner=gui" "flash real cancel: lock owner=gui"
contains "$out" "op=flash" "flash real cancel: lock op=flash"
out=$(ctl flash-cancel 2>&1); rc=$?
eq "$rc" "0" "flash real cancel: cancel rc=0"
wait_lock_free && ok "flash real cancel: lock released" || bad "flash real cancel: lock held"
st=$(cat "$C_RUN/flash.state" 2>/dev/null)
contains "$st" "state=cancelled" "flash real cancel: state=cancelled"
contains "$st" "message=已中止" "flash real cancel: cancel message"
not_contains "$st" "state=done" "flash real cancel: never done"
[ ! -f "$C_RUN/flash.pid" ] && ok "flash real cancel: flash.pid removed" || bad "flash real cancel: flash.pid remains"
out=$(ctl image-delete other.img 2>&1); rc=$?
eq "$rc" "0" "flash real cancel: image-delete succeeds after lock release"
[ ! -f "$C_ROOT/images/other.img" ] && ok "flash real cancel: image deleted after release" || bad "flash real cancel: image remains"
rm -f "$C_ROOT/dev/recfifo"

# ===========================================================================
# 6) backup to cache: boot/recovery, naming, md5, list, verify, overwrite,
#    no-space, system stream-only, delete
# ===========================================================================
mk_case backup_cache
mk_random "$C_ROOT/dev/bootdev" 131072
mk_random "$C_ROOT/dev/recdev" 262144
mk_random "$C_ROOT/dev/sysdev" 393216
cat >>"$C_CONF" <<EOF
BOOT_PART_DEV=$C_ROOT/dev/bootdev
RECOVERY_PART_DEV=$C_ROOT/dev/recdev
SYSTEM_PART_DEV=$C_ROOT/dev/sysdev
EOF
boot_md5=$(md5_of "$C_ROOT/dev/bootdev")
rec_md5=$(md5_of "$C_ROOT/dev/recdev")
out=$(ctl backup-start boot dest=cache name=boot-test.img 2>&1); rc=$?
eq "$rc" "0" "backup cache boot: rc=0"
contains "$out" "ok=1" "backup cache boot: ok=1"
contains "$out" "state=running" "backup cache boot: state=running"
contains "$out" "dest=cache" "backup cache boot: dest=cache"
contains "$out" "name=boot-test.img" "backup cache boot: name"
contains "$out" "total=131072" "backup cache boot: total"
contains "$out" "owner=gui" "backup cache boot: owner=gui"
wait_file "$C_RUN/backup.state" "state=done" 500 \
    && ok "backup cache boot: done" || bad "backup cache boot: no done"
wait_lock_free && ok "backup cache boot: lock released" || bad "backup cache boot: lock held"
st=$(cat "$C_RUN/backup.state" 2>/dev/null)
contains "$st" "md5=$boot_md5" "backup cache boot: state md5 matches"
contains "$st" "percent=100" "backup cache boot: percent=100"
contains "$st" "written=131072" "backup cache boot: written=total"
contains "$st" "partition=boot" "backup cache boot: partition"
contains "$st" "name=boot-test.img" "backup cache boot: name in state"
eq "$(md5_of "$C_ROOT/cache/backups/boot-test.img")" "$boot_md5" "backup cache boot: file md5 matches"
eq "$(wc -c <"$C_ROOT/cache/backups/boot-test.img" | tr -d ' ')" "131072" "backup cache boot: file size"

out=$(ctl backup-start recovery dest=cache owner=web 2>&1); rc=$?
eq "$rc" "0" "backup cache recovery default name: rc=0"
rec_name=$(field "$out" name)
case "$rec_name" in recovery-*.img) ok "backup cache: default naming recovery-YYYYMMDD-HHMMSS.img" ;; *) bad "backup cache: default naming" "got [$rec_name]" ;; esac
contains "$out" "owner=web" "backup cache: owner=web"
wait_file "$C_RUN/backup.state" "state=done" 500 \
    && ok "backup cache recovery: done" || bad "backup cache recovery: no done"
wait_lock_free || true
[ -f "$C_ROOT/cache/backups/$rec_name" ] && ok "backup cache recovery: file created" || bad "backup cache recovery: file missing"
eq "$(md5_of "$C_ROOT/cache/backups/$rec_name")" "$rec_md5" "backup cache recovery: md5 matches"

out=$(ctl backup-list 2>&1)
contains "$out" "backup|boot-test.img|boot|131072|$boot_md5|" "backup-list: boot entry metadata"
contains "$out" "backup|$rec_name|recovery|262144|$rec_md5|" "backup-list: recovery entry metadata"
contains "$out" "source=/cache/backups/boot-test.img" "backup-list: source path"
contains "$out" "stock=0" "backup-list: non-stock flag"
mk_zeros "$C_ROOT/cache/backups/preflash-boot-20261218-000000.img" 2048
mk_zeros "$C_ROOT/cache/backups/recovery-orig.img" 2048
out=$(ctl backup-list 2>&1)
contains "$out" "backup|preflash-boot-20261218-000000.img|boot|2048|" "backup-list: preflash-boot partition=boot"
contains "$out" "backup|recovery-orig.img|recovery|2048|" "backup-list: stock partition=recovery"
contains "$out" "stock=1" "backup-list: stock flag recovery-orig"
rm -f "$C_ROOT/cache/backups/preflash-boot-20261218-000000.img" "$C_ROOT/cache/backups/recovery-orig.img"

out=$(ctl backup-verify boot-test.img 2>&1); rc=$?
eq "$rc" "0" "backup-verify: rc=0"
contains "$out" "ok=1" "backup-verify: ok=1"
contains "$out" "md5=$boot_md5" "backup-verify: md5"
contains "$out" "size=131072" "backup-verify: size"

out=$(ctl backup-start boot dest=cache name=boot-test.img 2>&1); rc=$?
eq "$rc" "1" "backup cache overwrite without flag: rc=1"
contains "$out" "error=exists" "backup cache overwrite without flag: error=exists"
wait_lock_free && ok "backup cache exists: lock released" || bad "backup cache exists: lock held"
eq "$(md5_of "$C_ROOT/cache/backups/boot-test.img")" "$boot_md5" "backup cache exists: old backup unchanged"

printf 'CHANGED-CONTENT!' | dd of="$C_ROOT/dev/bootdev" conv=notrunc 2>/dev/null
boot_md5_new=$(md5_of "$C_ROOT/dev/bootdev")
out=$(ctl backup-start boot dest=cache name=boot-test.img overwrite=1 2>&1); rc=$?
eq "$rc" "0" "backup cache overwrite=1: rc=0"
wait_file "$C_RUN/backup.state" "state=done" 500 \
    && ok "backup cache overwrite=1: done" || bad "backup cache overwrite=1: no done"
wait_lock_free || true
eq "$(md5_of "$C_ROOT/cache/backups/boot-test.img")" "$boot_md5_new" "backup cache overwrite=1: file replaced"

out=$(NETREC_CACHE_FREE_OVERRIDE=1000 ctl backup-start recovery dest=cache name=rec-nospace.img 2>&1); rc=$?
eq "$rc" "1" "backup cache no-space: rc=1"
contains "$out" "error=no-space" "backup cache no-space: error=no-space"
[ ! -f "$C_ROOT/cache/backups/rec-nospace.img" ] && ok "backup cache no-space: no file" || bad "backup cache no-space: file created"
[ ! -d "$C_RUN/lock.d" ] && ok "backup cache no-space: no lock" || bad "backup cache no-space: lock left"

out=$(ctl backup-start system dest=cache name=sys-cache.img 2>&1); rc=$?
eq "$rc" "1" "backup cache system: rc=1"
contains "$out" "error=stream-only" "backup cache system: error=stream-only"
contains "$out" "message=system 分区较大，只能直接保存到电脑" "backup cache system: message"
[ ! -f "$C_ROOT/cache/backups/sys-cache.img" ] && ok "backup cache system: no file" || bad "backup cache system: file created"

out=$(ctl backup-delete boot-test.img 2>&1); rc=$?
eq "$rc" "0" "backup-delete: rc=0"
contains "$out" "ok=1" "backup-delete: ok=1"
[ ! -f "$C_ROOT/cache/backups/boot-test.img" ] && ok "backup-delete: removed" || bad "backup-delete: still exists"
out=$(ctl backup-delete boot-test.img 2>&1); rc=$?
eq "$rc" "1" "backup-delete missing: rc=1"
contains "$out" "error=not-found" "backup-delete missing: not-found"

mk_case backup_cancel_cache
mkfifo "$C_ROOT/dev/bootfifo"
cat >>"$C_CONF" <<EOF
BOOT_PART_DEV=$C_ROOT/dev/bootfifo
BOOT_PART_SIZE=65536
EOF
out=$(NETREC_CACHE_FREE_OVERRIDE=999999999 ctl backup-start boot dest=cache name=boot-fifo.img 2>&1); rc=$?
eq "$rc" "0" "backup cache cancel: start rc=0 on blocking fifo source"
wait_file "$C_RUN/backup.state" "state=running" 200 || true
[ -d "$C_RUN/lock.d" ] && ok "backup cache cancel: lock held while running" || bad "backup cache cancel: no lock"
out=$(ctl backup-cancel 2>&1); rc=$?
eq "$rc" "0" "backup cache cancel: cancel rc=0"
wait_lock_free && ok "backup cache cancel: lock released" || bad "backup cache cancel: lock held"
st=$(cat "$C_RUN/backup.state" 2>/dev/null)
contains "$st" "state=cancelled" "backup cache cancel: state=cancelled"
not_contains "$st" "state=done" "backup cache cancel: never done"
[ ! -f "$C_ROOT/cache/backups/boot-fifo.img" ] && ok "backup cache cancel: no output file" || bad "backup cache cancel: output file left"
[ ! -f "$C_RUN/backup.pid" ] && ok "backup cache cancel: backup.pid removed" || bad "backup cache cancel: backup.pid remains"
rm -f "$C_ROOT/dev/bootfifo"

# ===========================================================================
# 7) streaming backup: offer/token once, md5/state, owner=web, cancel,
#    expiry, disconnect releases lock + cancelled
# ===========================================================================
mk_case stream_ok
mk_random "$C_ROOT/dev/bootdev" 1048699
cat >>"$C_CONF" <<EOF
BOOT_PART_DEV=$C_ROOT/dev/bootdev
EOF
boot_md5=$(md5_of "$C_ROOT/dev/bootdev")
out=$(ctl backup-start boot dest=stream name=boot-stream.img 2>&1); rc=$?
eq "$rc" "0" "backup stream offer: rc=0"
contains "$out" "ok=1" "backup stream offer: ok=1"
contains "$out" "state=offer" "backup stream offer: state=offer"
contains "$out" "dest=stream" "backup stream offer: dest=stream"
contains "$out" "total=1048699" "backup stream offer: total"
contains "$out" "owner=gui" "backup stream offer: owner=gui"
contains "$out" "expires_in=300" "backup stream offer: expires_in=300"
contains "$out" "message=请在电脑网页端接收" "backup stream offer: device message"
contains "$out" "url=http://" "backup stream offer: url http"
tok=$(field "$out" token)
url=$(field "$out" url)
opid=$(field "$out" opid)
sname=$(field "$out" name)
expires=$(field "$out" expires)
[ -n "$tok" ] && ok "backup stream offer: token present" || bad "backup stream offer: no token"
case "$url" in *"/api/backups/stream?token=$tok"*) ok "backup stream offer: url has /api/backups/stream?token=" ;; *) bad "backup stream offer: url [$url]" ;; esac
is_num() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; esac; return 0; }
is_num "$expires" && ok "backup stream offer: expires numeric" || bad "backup stream offer: expires [$expires]"
st=$(cat "$C_RUN/backup.state" 2>/dev/null)
contains "$st" "state=offer" "backup stream offer: backup.state offer"
contains "$st" "token=$tok" "backup stream offer: state token"
contains "$st" "expires_in=300" "backup stream offer: state expires_in"
contains "$st" "expires_at=$expires" "backup stream offer: state expires_at"
contains "$st" "url=$url" "backup stream offer: state url"
out=$(ctl backup-status 2>&1)
contains "$out" "state=offer" "backup-status offer: state"
contains "$out" "token=$tok" "backup-status offer: token"
contains "$out" "expires_in=300" "backup-status offer: expires_in"
contains "$out" "md5=" "backup-status offer: md5 field"
contains "$out" "error=" "backup-status offer: error field"
contains "$out" "owner=gui" "backup-status offer: owner"
contains "$out" "opid=$opid" "backup-status offer: opid"
[ -d "$C_RUN/lock.d" ] && ok "backup stream offer: lock held" || bad "backup stream offer: no lock"
[ -f "$C_RUN/lock.info" ] && ok "backup stream offer: lock.info mirror exists" || bad "backup stream offer: no lock.info mirror"
linfo=$(cat "$C_RUN/lock.info" 2>/dev/null)
contains "$linfo" "owner=gui" "lock.info: owner"
contains "$linfo" "op=backup-stream" "lock.info: op"
contains "$linfo" "opid=$opid" "lock.info: opid"
contains "$linfo" "partition=boot" "lock.info: partition"
contains "$linfo" "token=$tok" "lock.info: token"
contains "$linfo" "expires_at=$expires" "lock.info: expires_at"
contains "$(ctl status 2>&1)" "lock=backup-stream" "backup stream offer: status lock=backup-stream"
[ -f "$C_RUN/stream.offer" ] && ok "backup stream offer: stream.offer exists" || bad "backup stream offer: no offer file"

ctl backup-stream-read boot wrongtoken >"$C_WORK/wrong.bin" 2>"$C_WORK/wrong.err"; rc=$?
eq "$rc" "1" "stream read wrong token: rc=1"
contains "$(cat "$C_WORK/wrong.err" 2>/dev/null)" "error=bad-token" "stream read wrong token: stderr bad-token"
[ -d "$C_RUN/lock.d" ] && ok "stream read wrong token: offer still holds lock" || bad "stream read wrong token: lock lost"

ctl backup-stream-read boot "$tok" >"$C_WORK/stream.bin" 2>"$C_WORK/stream.err"; rc=$?
eq "$rc" "0" "stream read valid token: rc=0"
eq "$(wc -c <"$C_WORK/stream.bin" | tr -d ' ')" "1048699" "stream read: output length matches partition"
eq "$(md5_of "$C_WORK/stream.bin")" "$boot_md5" "stream read: output bytes match partition"
wait_lock_free && ok "stream read done: lock released" || bad "stream read done: lock held"
st=$(cat "$C_RUN/backup.state" 2>/dev/null)
contains "$st" "state=done" "stream read: backup.state state=done"
contains "$st" "md5=$boot_md5" "stream read: state md5 matches"
contains "$st" "partition=boot" "stream read: partition=boot"
contains "$st" "dest=stream" "stream read: dest=stream"
contains "$st" "name=boot-stream.img" "stream read: name preserved"
contains "$st" "error=" "stream read: error field present"
eq "$(field "$st" error)" "" "stream read: no error value on success"
contains "$st" "token=" "stream read done: token cleared"
not_contains "$st" "token=$tok" "stream read done: token not leaked"
[ ! -f "$C_RUN/stream.offer" ] && [ ! -f "$C_RUN/stream.active" ] \
    && ok "stream read done: offer/active consumed" || bad "stream read done: session files left"

ctl backup-stream-read boot "$tok" >"$C_WORK/again.bin" 2>"$C_WORK/again.err"; rc=$?
eq "$rc" "1" "stream token one-time: reuse rc=1"
contains "$(cat "$C_WORK/again.err" 2>/dev/null)" "error=bad-token" "stream token one-time: bad-token on reuse"

# offer cancel via backup-cancel + owner=web
mk_case stream_cancel
mk_zeros "$C_ROOT/dev/recdev" 4096
cat >>"$C_CONF" <<EOF
RECOVERY_PART_DEV=$C_ROOT/dev/recdev
EOF
out=$(NETREC_LOCK_OWNER=web ctl backup-start recovery dest=stream 2>&1); rc=$?
eq "$rc" "0" "stream offer owner=web (NETREC_LOCK_OWNER): rc=0"
contains "$out" "owner=web" "stream offer owner=web: output owner"
contains "$out" "message=等待网页端接收" "stream offer owner=web: message"
[ -d "$C_RUN/lock.d" ] && ok "stream offer owner=web: lock held" || bad "stream offer owner=web: no lock"
out=$(ctl backup-cancel 2>&1); rc=$?
eq "$rc" "0" "stream offer cancel: rc=0"
wait_lock_free && ok "stream offer cancel: lock released" || bad "stream offer cancel: lock held"
st=$(cat "$C_RUN/backup.state" 2>/dev/null)
contains "$st" "state=cancelled" "stream offer cancel: state=cancelled"
contains "$st" "dest=stream" "stream offer cancel: dest=stream"
[ ! -f "$C_RUN/stream.offer" ] && ok "stream offer cancel: offer removed" || bad "stream offer cancel: offer remains"

# lazy read-path cleanup of expired offer (no waiter): backup-status/status clear it
mk_case stream_lazy
mk_zeros "$C_ROOT/dev/bootdev" 4096
put_lock web backup-stream op-lazy "$$" boot-stream.img boot "流式备份"
cat >"$C_RUN/stream.offer" <<EOF
token=deadbeef
partition=boot
name=boot-lazy.img
opid=op-lazy
owner=web
expires=1
state=offer
EOF
cat >"$C_RUN/backup.state" <<EOF
state=offer
percent=0
written=0
total=4096
speed=0
partition=boot
name=boot-lazy.img
dest=stream
md5=
message=等待网页端接收
opid=op-lazy
owner=web
phase=offer
token=deadbeef
expires_at=1
expires_in=300
url=http://x/api/backups/stream?token=deadbeef
EOF
out=$(ctl backup-status 2>&1); rc=$?
eq "$rc" "0" "stream lazy cleanup: backup-status rc=0"
contains "$out" "state=cancelled" "stream lazy cleanup: state=cancelled"
contains "$out" "error=token-expired" "stream lazy cleanup: error=token-expired"
[ ! -f "$C_RUN/stream.offer" ] && ok "stream lazy cleanup: offer removed" || bad "stream lazy cleanup: offer remains"
[ ! -d "$C_RUN/lock.d" ] && ok "stream lazy cleanup: lock released" || bad "stream lazy cleanup: lock remains"
[ ! -f "$C_RUN/lock.info" ] && ok "stream lazy cleanup: lock.info removed" || bad "stream lazy cleanup: lock.info remains"

# token expiry (TTL=1s)
mk_case stream_expire
mk_zeros "$C_ROOT/dev/bootdev" 4096
cat >>"$C_CONF" <<EOF
BOOT_PART_DEV=$C_ROOT/dev/bootdev
EOF
out=$(NETREC_STREAM_TTL=1 ctl backup-start boot dest=stream 2>&1); rc=$?
eq "$rc" "0" "stream expiry: offer rc=0"
tok=$(field "$out" token)
wait_file "$C_RUN/backup.state" "state=cancelled" 300 \
    && ok "stream expiry: state becomes cancelled" || bad "stream expiry: no cancelled state"
wait_file "$C_RUN/backup.state" "error=token-expired" 20 || true
st=$(cat "$C_RUN/backup.state" 2>/dev/null)
contains "$st" "error=token-expired" "stream expiry: error=token-expired"
contains "$st" "state=cancelled" "stream expiry: state=cancelled"
wait_lock_free && ok "stream expiry: lock released" || bad "stream expiry: lock held"
[ ! -f "$C_RUN/stream.offer" ] && ok "stream expiry: offer removed" || bad "stream expiry: offer remains"
ctl backup-stream-read boot "$tok" >"$C_WORK/exp.bin" 2>"$C_WORK/exp.err"; rc=$?
eq "$rc" "1" "stream expiry: token unusable after expiry"
contains "$(cat "$C_WORK/exp.err" 2>/dev/null)" "error=bad-token" "stream expiry: stderr bad-token"

# client disconnect mid-stream -> cancelled + lock released
mk_case stream_disconnect
mk_random "$C_ROOT/dev/bootdev" 1048699
cat >>"$C_CONF" <<EOF
BOOT_PART_DEV=$C_ROOT/dev/bootdev
EOF
out=$(ctl backup-start boot dest=stream name=boot-disc.img 2>&1); rc=$?
eq "$rc" "0" "stream disconnect: offer rc=0"
tok=$(field "$out" token)
ctl backup-stream-read boot "$tok" 2>"$C_WORK/disc.err" | head -c 1024 >"$C_WORK/head.bin"
eq "$(wc -c <"$C_WORK/head.bin" | tr -d ' ')" "1024" "stream disconnect: client got partial prefix"
wait_file "$C_RUN/backup.state" "state=cancelled" 300 \
    && ok "stream disconnect: state cancelled" || bad "stream disconnect: not cancelled"
wait_lock_free && ok "stream disconnect: lock released" || bad "stream disconnect: lock held"
st=$(cat "$C_RUN/backup.state" 2>/dev/null)
contains "$st" "state=cancelled" "stream disconnect: state=cancelled"
contains "$st" "error=client-abort" "stream disconnect: error=client-abort"
not_contains "$st" "state=done" "stream disconnect: never done"
[ ! -f "$C_RUN/stream.active" ] && ok "stream disconnect: active session cleaned" || bad "stream disconnect: active left"

# ===========================================================================
# 8) restore: check/confirm/system danger/verify-failed/cancel
# ===========================================================================
mk_case restore
mk_zeros "$C_ROOT/dev/recdev" 524288
mk_zeros "$C_ROOT/dev/sysdev" 1048576
cat >>"$C_CONF" <<EOF
RECOVERY_PART_DEV=$C_ROOT/dev/recdev
SYSTEM_PART_DEV=$C_ROOT/dev/sysdev
RECOVERY_PART_SIZE=524288
SYSTEM_PART_SIZE=1048576
EOF
mk_bootimg "$C_ROOT/cache/backups/recovery-r1.img"
mk_zeros "$C_ROOT/cache/backups/system-r1.img" 65536
mk_zeros "$C_ROOT/cache/backups/recovery-big.img" 2097152
r1_md5=$(md5_of "$C_ROOT/cache/backups/recovery-r1.img")
s1_md5=$(md5_of "$C_ROOT/cache/backups/system-r1.img")

out=$(ctl restore-check recovery-r1.img recovery 2>&1); rc=$?
eq "$rc" "0" "restore-check: rc=0"
contains "$out" "ok=1" "restore-check: ok=1"
contains "$out" "name=recovery-r1.img" "restore-check: name"
contains "$out" "size=12288" "restore-check: size"
contains "$out" "md5=$r1_md5" "restore-check: md5"
contains "$out" "partition=recovery" "restore-check: partition"
contains "$out" "part_size=524288" "restore-check: part_size"
contains "$out" "part_dev=$C_ROOT/dev/recdev" "restore-check: part_dev"
contains "$out" "risk=low" "restore-check: risk"
contains "$out" "stock=0" "restore-check: stock=0 non-stock"
contains "$out" "source=cache" "restore-check: source=cache"
contains "$out" "danger_required=0" "restore-check: danger_required=0 recovery"
out=$(ctl restore-check system-r1.img system 2>&1); rc=$?
eq "$rc" "0" "restore-check system: rc=0"
contains "$out" "ok=1" "restore-check system: ok=1"
contains "$out" "danger_required=1" "restore-check system: danger_required=1"

out=$(ctl restore-check missing.img recovery 2>&1); rc=$?
eq "$rc" "1" "restore-check missing: rc=1"
contains "$out" "error=not-found" "restore-check missing: error=not-found"
out=$(ctl restore-check recovery-r1.img modem 2>&1); rc=$?
eq "$rc" "1" "restore-check bad target: rc=1"
contains "$out" "error=bad-target" "restore-check bad target: bad-target"
out=$(ctl restore-check recovery-big.img recovery 2>&1); rc=$?
eq "$rc" "1" "restore-check too-large: rc=1"
contains "$out" "error=too-large" "restore-check too-large: too-large"

out=$(ctl restore-start recovery-r1.img recovery 2>&1); rc=$?
eq "$rc" "1" "restore without confirm: rc=1"
contains "$out" "error=confirm-required" "restore without confirm: error=confirm-required"
[ ! -d "$C_RUN/lock.d" ] && ok "restore without confirm: no lock" || bad "restore without confirm: lock left"

out=$(ctl restore-start system-r1.img system confirm=1 2>&1); rc=$?
eq "$rc" "1" "restore system without danger_ack: rc=1"
contains "$out" "error=danger-ack-required" "restore system without danger_ack: error"
[ ! -d "$C_RUN/lock.d" ] && ok "restore system without danger_ack: no lock" || bad "restore system without danger_ack: lock left"

out=$(ctl restore-start recovery-r1.img recovery confirm=1 owner=web 2>&1); rc=$?
eq "$rc" "0" "restore recovery: rc=0"
contains "$out" "ok=1" "restore recovery: ok=1"
contains "$out" "state=running" "restore recovery: state=running"
contains "$out" "owner=web" "restore recovery: owner=web"
wait_file "$C_RUN/restore.state" "state=done" 500 \
    && ok "restore recovery: done" || bad "restore recovery: no done"
wait_lock_free && ok "restore recovery: lock released" || bad "restore recovery: lock held"
st=$(cat "$C_RUN/restore.state" 2>/dev/null)
contains "$st" "state=done" "restore recovery: state=done"
contains "$st" "percent=100" "restore recovery: percent=100"
contains "$st" "verify_md5=$r1_md5" "restore recovery: verify_md5 matches"
contains "$st" "md5=$r1_md5" "restore recovery: md5 matches"
eq "$(head -c 12288 "$C_ROOT/dev/recdev" | md5sum | cut -d' ' -f1)" "$r1_md5" \
    "restore recovery: target bytes match backup"

out=$(ctl restore-start system-r1.img system confirm=1 danger_ack=1 2>&1); rc=$?
eq "$rc" "0" "restore system danger_ack: rc=0"
wait_file "$C_RUN/restore.state" "state=done" 500 \
    && ok "restore system danger_ack: done" || bad "restore system danger_ack: no done"
wait_lock_free || true
st=$(cat "$C_RUN/restore.state" 2>/dev/null)
contains "$st" "state=done" "restore system danger_ack: state=done"
contains "$st" "verify_md5=$s1_md5" "restore system danger_ack: verify_md5"
eq "$(head -c 65536 "$C_ROOT/dev/sysdev" | md5sum | cut -d' ' -f1)" "$s1_md5" \
    "restore system danger_ack: target bytes match backup"

mk_zeros "$C_ROOT/cache/backups/recovery-r2.img" 65536
p="$C_ROOT/cache/backups/recovery-r2.img"
sz=$(wc -c <"$p" | tr -d ' ')
mt=$(stat -c %Y "$p")
printf '%s|%s|%s|%s\n' "$p" "$sz" "$mt" "00000000000000000000000000000000" >>"$C_RUN/md5.cache"
out=$(ctl restore-start recovery-r2.img recovery confirm=1 2>&1); rc=$?
eq "$rc" "0" "restore verify mismatch: start rc=0"
wait_file "$C_RUN/restore.state" "error=verify-failed" 500 \
    && ok "restore verify mismatch: state error=verify-failed" || bad "restore verify mismatch: no verify-failed"
wait_lock_free && ok "restore verify mismatch: lock released" || bad "restore verify mismatch: lock held"
st=$(cat "$C_RUN/restore.state" 2>/dev/null)
contains "$st" "state=error" "restore verify mismatch: state=error"
contains "$st" "error=verify-failed" "restore verify mismatch: error token"
not_contains "$st" "state=done" "restore verify mismatch: never done"

# legacy RAM stock recovery-orig.img (read-only fallback) + rollback from stock cache
mk_zeros "$C_ROOT/images/recovery-orig.img" 16384
out=$(ctl restore-check recovery-orig.img recovery 2>&1); rc=$?
eq "$rc" "0" "restore-check legacy stock: rc=0"
contains "$out" "stock=1" "restore-check legacy stock: stock=1"
contains "$out" "source=ram" "restore-check legacy stock: source=ram"
out=$(ctl rollback-start 2>&1); rc=$?
contains "$out" "rollback_msg=未执行回滚" "rollback-start: legacy stock fallback recognized"
mk_zeros "$C_ROOT/cache/backups/recovery-orig.img" 16384
rm -f "$C_ROOT/images/recovery-orig.img"
out=$(ctl rollback-start 2>&1); rc=$?
contains "$out" "rollback_msg=未执行回滚" "rollback-start: cache stock fallback recognized"

mk_case restore_cancel
mkfifo "$C_ROOT/dev/recfifo"
mk_zeros "$C_ROOT/cache/backups/recovery-fifo.img" 65536
cat >>"$C_CONF" <<EOF
RECOVERY_PART_DEV=$C_ROOT/dev/recfifo
PART_SIZE_OVERRIDE=65536
EOF
out=$(ctl restore-start recovery-fifo.img recovery confirm=1 2>&1); rc=$?
eq "$rc" "0" "restore cancel: start rc=0 on blocking fifo target"
wait_file "$C_RUN/restore.state" "state=running" 100 || true
[ -d "$C_RUN/lock.d" ] && ok "restore cancel: lock held while running" || bad "restore cancel: no lock"
out=$(ctl restore-cancel 2>&1); rc=$?
eq "$rc" "0" "restore cancel: cancel rc=0"
wait_lock_free && ok "restore cancel: lock released" || bad "restore cancel: lock held"
st=$(cat "$C_RUN/restore.state" 2>/dev/null)
contains "$st" "state=cancelled" "restore cancel: state=cancelled"
not_contains "$st" "state=done" "restore cancel: never done"
[ ! -f "$C_RUN/restore.pid" ] && ok "restore cancel: restore.pid removed" || bad "restore cancel: restore.pid remains"
rm -f "$C_ROOT/dev/recfifo"

# ===========================================================================
# 9) ui-prefs
# ===========================================================================
mk_case ui_prefs
out=$(ctl ui-prefs 2>&1); rc=$?
eq "$rc" "0" "ui-prefs defaults: rc=0"
contains "$out" "theme=dark" "ui-prefs defaults: theme=dark"
contains "$out" "lang=zh" "ui-prefs defaults: lang=zh"
out=$(ctl ui-prefs-set theme=light lang=en 2>&1); rc=$?
eq "$rc" "0" "ui-prefs-set valid: rc=0"
contains "$out" "ok=1" "ui-prefs-set valid: ok=1"
contains "$out" "theme=light" "ui-prefs-set valid: theme"
contains "$out" "lang=en" "ui-prefs-set valid: lang"
contains "$(cat "$C_ROOT/cache/netrec-ui.conf" 2>/dev/null)" "theme=light" "ui-prefs-set: persisted theme"
contains "$(cat "$C_ROOT/cache/netrec-ui.conf" 2>/dev/null)" "lang=en" "ui-prefs-set: persisted lang"
out=$(ctl ui-prefs 2>&1)
contains "$out" "theme=light" "ui-prefs readback: theme=light"
contains "$out" "lang=en" "ui-prefs readback: lang=en"
out=$(ctl ui-prefs-set theme=neon 2>&1); rc=$?
eq "$rc" "1" "ui-prefs-set invalid theme: rc=1"
contains "$out" "error=bad-value" "ui-prefs-set invalid theme: error=bad-value"
contains "$(ctl ui-prefs 2>&1)" "theme=light" "ui-prefs-set invalid theme: old pref kept"
out=$(ctl ui-prefs-set lang=fr 2>&1); rc=$?
eq "$rc" "1" "ui-prefs-set invalid lang: rc=1"
contains "$out" "error=bad-value" "ui-prefs-set invalid lang: error=bad-value"
out=$(ctl ui-prefs-set foo=bar 2>&1); rc=$?
eq "$rc" "1" "ui-prefs-set unknown key: rc=1"
contains "$out" "error=bad-request" "ui-prefs-set unknown key: error=bad-request"

# ===========================================================================
# 10) logs + dmesg-summary
# ===========================================================================
mk_case logs
printf 'line1\033[31mred\007end\nline2\n' >"$C_ROOT/tmp/netrec.log"
printf 'gui log line\n' >"$C_ROOT/cache/nura-gui.log"
printf 'ctl log line\n' >>"$C_RUN/netrec-ctl.log"
out=$(ctl log-list 2>&1); rc=$?
eq "$rc" "0" "log-list: rc=0"
contains "$out" "log|netrec|/tmp/netrec.log|" "log-list: netrec source"
contains "$out" "log|gui|/cache/nura-gui.log|" "log-list: gui source"
contains "$out" "log|ctl|/tmp/netrec/netrec-ctl.log|" "log-list: ctl source"
contains "$out" "log|web|/tmp/netrec-web.log|0|0" "log-list: missing web log size=0 lines=0"
eq "$(printf '%s\n' "$out" | awk -F'|' 'NF != 5 { bad=1 } END { print bad+0 }')" "0" \
    "log-list: rows use log|id|path|size|lines (5 fields)"
eq "$(printf '%s\n' "$out" | grep -c '^log|')" "4" "log-list: 4 whitelisted sources"
out=$(ctl log-read netrec 1 2>&1); rc=$?
eq "$rc" "0" "log-read netrec: rc=0"
contains "$out" "line2" "log-read netrec: tail line"
case "$out" in *"$(printf '\033')"*) bad "log-read netrec: strips control bytes" ;; *) ok "log-read netrec: strips control bytes" ;; esac
case "$out" in *"$(printf '\007')"*) bad "log-read netrec: strips bell" ;; *) ok "log-read netrec: strips bell" ;; esac
out=$(ctl log-read /tmp/netrec.log 2>&1); rc=$?
eq "$rc" "0" "log-read by logical path: rc=0"
contains "$out" "line1" "log-read by logical path: content"
out=$(ctl log-read ctl 5 2>&1); rc=$?
eq "$rc" "0" "log-read ctl: rc=0"
contains "$out" "ctl log line" "log-read ctl: content"
ctl log-read bogus 5 >/dev/null 2>&1; rc=$?
eq "$rc" "1" "log-read unknown source: rc=1"
printf 'token=SECRET123 password=hunter2 ok\n' >>"$C_ROOT/tmp/netrec.log"
out=$(ctl log-read netrec 5 2>&1)
contains "$out" "token=<redacted>" "log-read: redacts token"
contains "$out" "password=<redacted>" "log-read: redacts password"
not_contains "$out" "SECRET123" "log-read: secret value absent"
not_contains "$out" "hunter2" "log-read: password value absent"

cat >"$C_WORK/dmesg.txt" <<'EOF'
[    0.10] random boot info line
[    0.20] wlan0: firmware error aa:bb:cc:dd:ee:ff token=SECRET123
[    0.30] usb device failed password=hunter2
[    0.40] harmless info line
EOF
out=$(FAKE_DMESG_FILE="$C_WORK/dmesg.txt" ctl dmesg-summary 10 2>&1); rc=$?
eq "$rc" "0" "dmesg-summary: rc=0"
contains "$out" "firmware error" "dmesg-summary: keeps relevant error line"
contains "$out" "<mac>" "dmesg-summary: redacts MAC address"
not_contains "$out" "aa:bb:cc:dd:ee:ff" "dmesg-summary: MAC absent"
contains "$out" "cred=<redacted>" "dmesg-summary: redacts credentials"
not_contains "$out" "SECRET123" "dmesg-summary: token absent"
not_contains "$out" "hunter2" "dmesg-summary: password absent"
not_contains "$out" "random boot info line" "dmesg-summary: filters unrelated lines"
not_contains "$out" "harmless info line" "dmesg-summary: filters harmless lines"
out=$(FAKE_DMESG_FILE="$C_WORK/dmesg.txt" ctl dmesg-summary 1 2>&1)
eq "$(printf '%s\n' "$out" | grep -c .)" "1" "dmesg-summary: honors line limit"

# ===========================================================================
# 11) ctl copy parity
# ===========================================================================
if cmp -s "$CTL" "$GUI_CTL"; then
    ok "ctl parity: gui/scripts/netrec-ctl.sh is byte-identical"
else
    bad "ctl parity: gui/scripts/netrec-ctl.sh differs from tools/nura/gui-netrec-ctl.sh"
fi

printf '\n%s (%d passed, %d failed)\n' \
    "$([ "$FAIL" -eq 0 ] && echo 'CTL V3 TESTS OK' || echo 'CTL V3 TESTS FAILED')" \
    "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
