#!/bin/sh
# test-ctl-flash.sh — host tests for the flash/rollback/scan part of
# scripts/netrec-ctl.sh (R22 P0-1 / P1-8 / P1-12).
#
# Runs the real ctl script in a sandbox (fake sync) and checks the behaviour
# the GUI relies on:
#   - flash-start validates the image and exits non-zero on failure while
#     printing state=error/error=... on stdout (P1-12)
#   - dry-run progress / done / dry-run does not touch the target partition
#   - flash-cancel -> state=cancelled + message=已中止 + preserved progress (P1-8)
#   - flash-clear -> idle, state file removed
#   - real write copies the image byte-exactly (md5) and reports done/real
#   - dd failure (/dev/full) -> state=error with error text
#   - scan-images prints the image list after dropping the md5 cache
#   - rollback-start failure/not-executed states + status passthrough
#
#   sh tests/test-ctl-flash.sh
set -u

TESTS_DIR=$(cd "$(dirname "$0")" && pwd)
GUI_DIR=$(cd "$TESTS_DIR/.." && pwd)
CTL="$GUI_DIR/scripts/netrec-ctl.sh"
[ -f "$CTL" ] || { echo "test-ctl-flash: missing $CTL" >&2; exit 2; }

WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT INT TERM
FAKEBIN="$WORK/bin"
mkdir -p "$FAKEBIN"
cat >"$FAKEBIN/sync" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$FAKEBIN/sync"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '     %s\n' "$2"; return 0; }
contains() { case "$1" in *"$2"*) ok "$3" ;; *) bad "$3" "missing: $2" ;; esac; }
not_contains() { case "$1" in *"$2"*) bad "$3" "unexpected: $2" ;; *) ok "$3" ;; esac; }
eq() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3" "got [$1] want [$2]"; fi; }

C_ROOT=""; C_RUN=""; C_CONF=""
mk_case() { # mk_case <name> <dryrun> [target_dev]
    _n=$1
    _dry=$2
    _target=${3:-}
    C_ROOT="$WORK/$_n/root"
    C_RUN="$WORK/$_n/run"
    C_CONF="$C_ROOT/etc/netrec/netrec.conf"
    rm -rf "$WORK/$_n"
    mkdir -p "$C_ROOT/etc/netrec" "$C_ROOT/dev" "$C_ROOT/images" "$C_ROOT/cache" "$C_RUN"
    if [ -z "$_target" ]; then
        _target="$C_ROOT/dev/sda15"
        head -c 8388608 /dev/zero >"$_target"
    fi
    cat >"$C_CONF" <<EOF
MODE=recovery
TARGET_PART=recovery
TARGET_PART_DEV=$_target
FLASH_DRYRUN=$_dry
IMAGES_DIRS="/images"
ROLLBACK_IMG="/cache/recovery-orig.img"
SSH_PORT=22
PART_SIZE_OVERRIDE=8388608
EOF
}

ctl() {
    (
        export NETREC_ROOT="$C_ROOT" NETREC_RUN="$C_RUN" NETREC_CONF="$C_CONF"
        export NETREC_DEVS_FILE="$C_ROOT/no-devs"
        export NETREC_SYS_BLOCK="$C_ROOT/no-sys"
        export NETREC_MISC_FALLBACK="/nonexistent/misc"
        export PATH="$FAKEBIN:/usr/bin:/bin"
        exec sh "$CTL" "$@"
    )
}

flash_state() { cat "$C_RUN/flash.state" 2>/dev/null; }

wait_state() { # wait_state <pattern> [tries]
    _pat=$1
    _tries=${2:-300}
    _i=0
    while [ "$_i" -lt "$_tries" ]; do
        _st=$(flash_state)
        case "$_st" in *"$_pat"*) printf '%s\n' "$_st"; return 0 ;; esac
        sleep 0.02
        _i=$((_i + 1))
    done
    return 1
}

mkimg() { # mkimg <path> <bytes> [random] — valid Android bootimg header + payload
    python3 - "$1" "$2" "${3:-zero}" <<'PY'
import os, struct, sys
path, total, mode = sys.argv[1], int(sys.argv[2]), sys.argv[3]
pg, k, r = 4096, 4096, 4096
hdr = b"ANDROID!" + struct.pack("<10I", k, 0, r, 0, 0, 0, 0, pg, 0, 0)
body = bytearray(hdr + b"\0" * (pg - len(hdr)))
if mode == "random":
    body += os.urandom(total - len(body))
else:
    body += b"\0" * (total - len(body))
with open(path, "wb") as f:
    f.write(body)
PY
}

# ---------------------------------------------------------------------------
# 1) flash-start failure paths (P1-12)
# ---------------------------------------------------------------------------
mk_case missing 1
out=$(ctl flash-start "/nonexistent/test-recovery.img" 2>&1); rc=$?
[ "$rc" -eq 1 ] && ok "missing image: flash-start exits 1" || bad "missing image: rc=$rc"
contains "$out" "state=error" "missing image: stdout carries state=error"
contains "$out" "error=镜像不存在" "missing image: stdout carries error text"
st=$(ctl flash-status 2>&1)
contains "$st" "state=error" "missing image: state file is error"
contains "$st" "error=镜像不存在: /nonexistent/test-recovery.img" \
    "missing image: error names the image path"
contains "$st" "dryrun=1" "missing image: dryrun flag reported"

mk_case empty 1
: >"$C_ROOT/images/empty.img"
out=$(ctl flash-start "$C_ROOT/images/empty.img" 2>&1); rc=$?
[ "$rc" -eq 1 ] && ok "empty image: flash-start exits 1" || bad "empty image: rc=$rc"
contains "$out" "error=镜像为空" "empty image: refuses zero-byte image"
contains "$(ctl flash-status 2>&1)" "state=error" "empty image: state file is error"

# ---------------------------------------------------------------------------
# 2) dry-run running -> cancel (P1-8) / clear
# ---------------------------------------------------------------------------
mk_case drycancel 1
mkimg "$C_ROOT/images/test-recovery.img" 8388608
out=$(ctl flash-start "$C_ROOT/images/test-recovery.img" 2>&1); rc=$?
eq "$rc" "0" "dry-run start: exits 0"
st=$(wait_state "message=写入中" 100)
contains "$st" "percent=" "dry-run start: running state has percent"
contains "$st" "written=" "dry-run start: running state has written"
contains "$st" "total=8388608" "dry-run start: running state has total"
contains "$st" "speed=" "dry-run start: running state has speed"
contains "$st" "image=test-recovery.img" "dry-run start: running state names image"
contains "$st" "dryrun=1" "dry-run start: dryrun=1"
contains "$st" "message=写入中" "dry-run start: running message"
out=$(ctl flash-cancel 2>&1); rc=$?
eq "$rc" "0" "flash-cancel exits 0"
contains "$out" "state=cancelled" "flash-cancel stdout is the new state"
st=$(ctl flash-status 2>&1)
contains "$st" "state=cancelled" "flash-cancel: state file is cancelled"
contains "$st" "message=已中止" "flash-cancel: message is 已中止"
contains "$st" "image=test-recovery.img" "flash-cancel: keeps image name"
not_contains "$st" "error=" "flash-cancel: no error= field (cleared)"
# percent must still match written/total (progress preserved consistently)
w=$(printf '%s\n' "$st" | sed -n 's/^written=//p')
t=$(printf '%s\n' "$st" | sed -n 's/^total=//p')
p=$(printf '%s\n' "$st" | sed -n 's/^percent=//p')
case "$w" in ''|*[!0-9]*) w=0 ;; esac
case "$t" in ''|*[!0-9]*) t=1 ;; esac
case "$p" in ''|*[!0-9]*) p=-1 ;; esac
[ "$t" -gt 0 ] && [ "$p" -eq "$((w * 100 / t))" ] \
    && ok "flash-cancel: preserved progress is consistent (pct=$p written=$w/$t)" \
    || bad "flash-cancel: inconsistent progress (pct=$p written=$w/$t)"
[ ! -f "$C_RUN/flash.pid" ] && ok "flash-cancel: flash.pid removed" \
    || bad "flash-cancel: flash.pid still present"

# flash-clear drops the state -> idle
out=$(ctl flash-clear 2>&1); rc=$?
eq "$rc" "0" "flash-clear exits 0"
[ ! -f "$C_RUN/flash.state" ] && ok "flash-clear: state file removed" \
    || bad "flash-clear: state file still present"
st=$(ctl flash-status 2>&1)
contains "$st" "state=idle" "flash-clear: flash-status back to idle"
contains "$st" "dryrun=1" "flash-status idle: dryrun reported"

# ---------------------------------------------------------------------------
# 3) dry-run completes; target partition untouched
# ---------------------------------------------------------------------------
mk_case drydone 1
mkimg "$C_ROOT/images/test-recovery.img" 8388608
head -c 8388608 /dev/zero >"$C_ROOT/dev/sda15"
printf 'UNCHANGED-TARGET' | dd of="$C_ROOT/dev/sda15" conv=notrunc 2>/dev/null
out=$(ctl flash-start "$C_ROOT/images/test-recovery.img" 2>&1); rc=$?
eq "$rc" "0" "dry-run done: start exits 0"
st=$(wait_state "message=试运行完成" 300)
contains "$st" "state=done" "dry-run done: state=done"
contains "$st" "percent=100" "dry-run done: percent=100"
contains "$st" "written=8388608" "dry-run done: written=total"
contains "$st" "image=test-recovery.img" "dry-run done: image name"
contains "$st" "dryrun=1" "dry-run done: dryrun=1"
contains "$st" "message=试运行完成（未写入设备）" "dry-run done: dry-run message"
eq "$(head -c 16 "$C_ROOT/dev/sda15")" "UNCHANGED-TARGET" \
    "dry-run done: target partition untouched"

# ---------------------------------------------------------------------------
# 4) real write: byte-exact copy + done message (P0-1 dryrun=0 path)
# ---------------------------------------------------------------------------
mk_case realdone 0
mkimg "$C_ROOT/images/test-recovery.img" 8388608 random
out=$(ctl flash-start "$C_ROOT/images/test-recovery.img" confirm=1 2>&1); rc=$?
eq "$rc" "0" "real write: start exits 0"
st=$(wait_state "message=写入完成" 400)
contains "$st" "state=done" "real write: reaches done"
contains "$st" "dryrun=0" "real write: dryrun=0"
contains "$st" "percent=100" "real write: percent=100"
contains "$st" "message=写入完成（已回读校验）" "real write: done message"
contains "$st" "speed=" "real write: done reports speed"
eq "$(wc -c <"$C_ROOT/dev/sda15" | tr -d ' ')" "8388608" "real write: target size matches"
eq "$(md5sum "$C_ROOT/images/test-recovery.img" | cut -d' ' -f1)" \
   "$(md5sum "$C_ROOT/dev/sda15" | cut -d' ' -f1)" \
   "real write: target md5 equals source image md5"

# ---------------------------------------------------------------------------
# 5) real write failure -> error state (/dev/full)
# ---------------------------------------------------------------------------
mk_case realfail 0 "/dev/full"
mkimg "$C_ROOT/images/test-recovery.img" 8388608
out=$(ctl flash-start "$C_ROOT/images/test-recovery.img" confirm=1 2>&1); rc=$?
eq "$rc" "0" "dd failure: start itself returns 0 (background write)"
st=$(wait_state "error=dd 写入失败" 400)
contains "$st" "state=error" "dd failure: state=error"
contains "$st" "dryrun=0" "dd failure: dryrun=0"
contains "$st" "percent=0" "dd failure: percent=0"
contains "$st" "written=0" "dd failure: written=0"
contains "$st" "total=8388608" "dd failure: total preserved"
contains "$st" "error=dd 写入失败（offset 0）" "dd failure: error text"

# ---------------------------------------------------------------------------
# 6) scan-images prints the image list; images agrees
# ---------------------------------------------------------------------------
mk_case images 1
mkimg "$C_ROOT/images/a.img" 1048576
mkimg "$C_ROOT/images/b.img" 2097152
out=$(ctl scan-images 2>&1); rc=$?
eq "$rc" "0" "scan-images exits 0"
contains "$out" "image|a.img|1048576|" "scan-images: lists a.img with size"
contains "$out" "image|b.img|2097152|" "scan-images: lists b.img with size"
[ "$(printf '%s\n' "$out" | grep -c '^image|')" -eq 2 ] \
    && ok "scan-images: prints exactly 2 image lines" \
    || bad "scan-images: expected 2 image lines"
[ -f "$C_RUN/md5.cache" ] && ok "scan-images: rebuilt md5 cache" \
    || bad "scan-images: md5 cache missing"
img_out=$(ctl images 2>&1)
[ "$(printf '%s\n' "$img_out" | grep -c '^image|')" -eq 2 ] \
    && ok "images: matches scan-images count" || bad "images: count mismatch"

# ---------------------------------------------------------------------------
# 7) rollback-start: missing backup -> failure state + status passthrough
# ---------------------------------------------------------------------------
mk_case rbfail 1
out=$(ctl rollback-start 2>&1); rc=$?
[ "$rc" -eq 1 ] && ok "rollback missing backup: exits 1" || bad "rollback missing: rc=$rc"
contains "$out" "rollback_done=1" "rollback missing: stdout rollback_done=1"
contains "$out" "rollback_msg=备份镜像不存在" "rollback missing: message printed"
st=$(ctl status 2>&1)
contains "$st" "rollback_done=1" "rollback missing: status includes state"
contains "$st" "rollback_msg=备份镜像不存在" "rollback missing: status carries message"

# dry-run rollback path (backup present, ROLLBACK_EXECUTE=0)
mk_case rbdry 1
head -c 4194304 /dev/zero >"$C_ROOT/cache/recovery-orig.img"
out=$(ctl rollback-start 2>&1); rc=$?
eq "$rc" "0" "rollback dry-run: exits 0"
contains "$out" "rollback_running=0" "rollback dry-run: stdout running=0"
contains "$out" "rollback_done=1" "rollback dry-run: stdout done=1"
contains "$out" "rollback_msg=未执行回滚：dry-run (ROLLBACK_EXECUTE=0)" \
    "rollback dry-run: explains why nothing was written"
st=$(ctl status 2>&1)
contains "$st" "rollback_available=1" "status: rollback_available=1 with backup"

# ---------------------------------------------------------------------------
# 8) status reports flash_dryrun from the config
# ---------------------------------------------------------------------------
mk_case status0 0
st=$(ctl status 2>&1)
contains "$st" "flash_dryrun=0" "status: flash_dryrun=0 reflects config"
contains "$st" "target_part=recovery" "status: target_part"
contains "$st" "target_dev=$C_ROOT/dev/sda15" "status: target_dev"

printf '\n%s (%d passed, %d failed)\n' \
    "$([ "$FAIL" -eq 0 ] && echo 'CTL FLASH TESTS OK' || echo 'CTL FLASH TESTS FAILED')" \
    "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
