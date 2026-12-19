#!/bin/sh
# gen-flash-fixtures.sh — (re)generate or verify the flash-protocol fixtures
# used by tests/shell_flash_probe.c.
#
# R22 P0-1: the fixtures must be *real* netrec-ctl.sh output, not hand-written
# strings, otherwise a protocol drift between the script and backend_shell.c
# would pass the tests again.  This script runs scripts/netrec-ctl.sh in a
# sandbox (NETREC_ROOT / NETREC_RUN / PATH stubs) and captures:
#
#   flash-status-idle.txt             flash-status with no state file
#   flash-status-running.txt          flash-status during a dry-run write
#   flash-status-done-dryrun.txt      flash-status after a dry-run finished
#   flash-status-done-real.txt        flash-status after a real dd to a file
#   flash-status-error-dryrun.txt     flash-start missing image -> state file
#   flash-start-error-missing.stdout.txt   what flash-start prints on stdout
#   flash-status-error-real.txt       dd failure (/dev/full) -> state file
#   flash-status-cancelled.txt        flash-cancel output after a dry-run start
#   flash-status-legacy-running.txt   same as running, old flash_* key names
#   reboot-error-no-misc.stdout.txt   reboot recovery with no misc partition
#   rollback-missing.stdout.txt       rollback-start with no backup image
#
# Usage:
#   sh tests/fixtures/gen-flash-fixtures.sh            # regenerate in place
#   sh tests/fixtures/gen-flash-fixtures.sh --check    # verify committed files
#
# Determinism: a fake `sleep` pauses the first dry-run progress step so the
# "running"/"cancelled" snapshots are taken at exactly written=4 MiB, and a
# fake `date` pins the speed calculation of the real-write case.
set -u

FIX=$(cd "$(dirname "$0")" && pwd)
GUI=$(cd "$FIX/../.." && pwd)
CTL="$GUI/scripts/netrec-ctl.sh"
MODE="${1:-generate}"
[ "$MODE" = "--check" ] && MODE=check

REAL_SLEEP=$(command -v sleep)
[ -n "$REAL_SLEEP" ] || { echo "gen-flash-fixtures: no sleep binary" >&2; exit 2; }
[ -f "$CTL" ] || { echo "gen-flash-fixtures: missing $CTL" >&2; exit 2; }

TMP=$(mktemp -d) || exit 1
trap 'rm -rf "$TMP"' EXIT INT TERM
OUT="$TMP/out"
FAKEBIN="$TMP/bin"
EMPTYSYS="$TMP/empty-sys"
mkdir -p "$OUT" "$FAKEBIN" "$EMPTYSYS/full" "$TMP/root-empty"
# /dev/full pseudo-size (8 MiB) so the real-write error case passes precheck
printf '16384\n' >"$EMPTYSYS/full/size"

# ---- fake CLI tools seen by the real ctl script ---------------------------
cat >"$FAKEBIN/sleep" <<EOF
#!/bin/sh
# R22 fixture hook: block the first dry-run step until the test captures it.
if [ "\${1:-}" = "0.1" ] && [ -n "\${FAKE_SLEEP_MARK:-}" ] && [ ! -e "\$FAKE_SLEEP_MARK" ]; then
    : >"\$FAKE_SLEEP_MARK"
    _i=0
    while [ "\$_i" -lt 400 ] && [ ! -e "\${FAKE_SLEEP_RELEASE:-/nonexistent}" ]; do
        "$REAL_SLEEP" 0.02
        _i=\$((_i + 1))
    done
    exit 0
fi
exec "$REAL_SLEEP" "\$@"
EOF
cat >"$FAKEBIN/date" <<'EOF'
#!/bin/sh
# pin `date +%s` so the ctl speed math for real writes is deterministic
echo 1700000000
EOF
cat >"$FAKEBIN/reboot" <<'EOF'
#!/bin/sh
printf 'reboot %s\n' "$*" >>"${FAKE_REBOOT_LOG:-/dev/null}"
exit 0
EOF
# A no-op sync: the fixture sandbox lives on tmpfs and we do not want the test
# to fsync the whole host filesystem on every real-write case.
cat >"$FAKEBIN/sync" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$FAKEBIN/sleep" "$FAKEBIN/date" "$FAKEBIN/reboot" "$FAKEBIN/sync"

rsleep() { "$REAL_SLEEP" "$1"; }

# run_ctl <root> <run> <conf> <args...>
run_ctl() {
    _r=$1
    _rn=$2
    _cf=$3
    shift 3
    NETREC_ROOT="$_r" NETREC_RUN="$_rn" NETREC_CONF="$_cf" \
    NETREC_DEVS_FILE="$TMP/no-devs" NETREC_SYS_BLOCK="$EMPTYSYS" \
    NETREC_MISC_FALLBACK="/nonexistent/misc-part" \
    PATH="$FAKEBIN:/usr/bin:/bin" \
    sh "$CTL" "$@"
}

# mk_case <name> <dryrun> [target_dev] -> echoes <case dir>
# Layout: <case>/root (NETREC_ROOT), <case>/run (NETREC_RUN), 8 MiB image.
mk_case() {
    _name=$1
    _dry=$2
    _target=${3:-}
    _d="$TMP/case-$_name"
    rm -rf "$_d"
    mkdir -p "$_d/root/etc/netrec" "$_d/root/images" "$_d/root/dev" "$_d/run"
    # valid Android boot image header (ANDROID! + header v0 fields)
    python3 - "$_d/root/images/test-recovery.img" 8388608 <<'PY'
import struct, sys
path, size = sys.argv[1], int(sys.argv[2])
hdr = b"ANDROID!" + struct.pack("<9I", 1, 0, 1, 0, 0, 0, 0, 4096, 0)
with open(path, "wb") as f:
    f.write(hdr)
    f.write(b"\0" * (size - len(hdr)))
PY
    if [ -z "$_target" ]; then
        _target="$_d/root/dev/sda15"
        head -c 8388608 /dev/zero >"$_target"
    fi
    cat >"$_d/root/etc/netrec/netrec.conf" <<EOF
MODE=recovery
TARGET_PART=recovery
TARGET_PART_DEV=$_target
MISC_PART_DEV=
FLASH_DRYRUN=$_dry
IMAGES_DIRS="/images"
ROLLBACK_IMG="/no-such-rollback.img"
SSH_PORT=22
EOF
    printf '%s\n' "$_d"
}

# wait_for_state <root> <run> <conf> <state> [tries] -> 0 once flash-status has it
wait_for_state() {
    _r=$1
    _rn=$2
    _cf=$3
    _want=$4
    _tries=${5:-400}
    _i=0
    while [ "$_i" -lt "$_tries" ]; do
        _st=$(run_ctl "$_r" "$_rn" "$_cf" flash-status 2>/dev/null)
        case "$_st" in
            *"state=$_want"*) printf '%s\n' "$_st"; return 0 ;;
        esac
        rsleep 0.02
        _i=$((_i + 1))
    done
    return 1
}

# ---- 1) idle --------------------------------------------------------------
D=$(mk_case idle 1)
run_ctl "$D/root" "$D/run" "$D/root/etc/netrec/netrec.conf" flash-status \
    >"$OUT/flash-status-idle.txt" 2>/dev/null

# ---- 2) running + done (dry-run), paused at the first progress step -------
D=$(mk_case dryrun 1)
export FAKE_SLEEP_MARK="$D/run/fake-sleep.mark"
export FAKE_SLEEP_RELEASE="$D/run/fake-sleep.release"
run_ctl "$D/root" "$D/run" "$D/root/etc/netrec/netrec.conf" \
    flash-start "$D/root/images/test-recovery.img" >/dev/null 2>&1
_i=0
while [ "$_i" -lt 300 ] && [ ! -e "$FAKE_SLEEP_MARK" ]; do
    rsleep 0.02
    _i=$((_i + 1))
done
if [ ! -e "$FAKE_SLEEP_MARK" ]; then
    echo "gen-flash-fixtures: dry-run writer never reached the sleep hook" >&2
    exit 1
fi
run_ctl "$D/root" "$D/run" "$D/root/etc/netrec/netrec.conf" flash-status \
    >"$OUT/flash-status-running.txt" 2>/dev/null
: >"$FAKE_SLEEP_RELEASE"
wait_for_state "$D/root" "$D/run" "$D/root/etc/netrec/netrec.conf" done \
    >"$OUT/flash-status-done-dryrun.txt" || {
    echo "gen-flash-fixtures: dry-run never reported done" >&2
    exit 1
}

# ---- 3) cancelled (dry-run paused, then flash-cancel) ---------------------
D=$(mk_case cancel 1)
export FAKE_SLEEP_MARK="$D/run/fake-sleep.mark"
export FAKE_SLEEP_RELEASE="$D/run/fake-sleep.release"
run_ctl "$D/root" "$D/run" "$D/root/etc/netrec/netrec.conf" \
    flash-start "$D/root/images/test-recovery.img" >/dev/null 2>&1
_i=0
while [ "$_i" -lt 300 ] && [ ! -e "$FAKE_SLEEP_MARK" ]; do
    rsleep 0.02
    _i=$((_i + 1))
done
[ -e "$FAKE_SLEEP_MARK" ] || {
    echo "gen-flash-fixtures: cancel case writer never paused" >&2
    exit 1
}
run_ctl "$D/root" "$D/run" "$D/root/etc/netrec/netrec.conf" flash-cancel \
    >"$OUT/flash-status-cancelled.txt" 2>/dev/null
: >"$FAKE_SLEEP_RELEASE"
unset FAKE_SLEEP_MARK FAKE_SLEEP_RELEASE

# ---- 4) done (real write to a regular file) -------------------------------
D=$(mk_case real 0)
run_ctl "$D/root" "$D/run" "$D/root/etc/netrec/netrec.conf" \
    flash-start "$D/root/images/test-recovery.img" dryrun=0 confirm=1 >/dev/null 2>&1
wait_for_state "$D/root" "$D/run" "$D/root/etc/netrec/netrec.conf" done \
    >"$OUT/flash-status-done-real.txt" || {
    echo "gen-flash-fixtures: real write never reported done" >&2
    exit 1
}

# ---- 5) error: missing image (dry-run) ------------------------------------
D=$(mk_case err-missing 1)
run_ctl "$D/root" "$D/run" "$D/root/etc/netrec/netrec.conf" \
    flash-start "/nonexistent/test-recovery.img" \
    >"$OUT/flash-start-error-missing.stdout.txt" 2>/dev/null
run_ctl "$D/root" "$D/run" "$D/root/etc/netrec/netrec.conf" flash-status \
    >"$OUT/flash-status-error-dryrun.txt" 2>/dev/null

# ---- 6) error: dd failure (real write to /dev/full) -----------------------
D=$(mk_case err-real 0 "/dev/full")
run_ctl "$D/root" "$D/run" "$D/root/etc/netrec/netrec.conf" \
    flash-start "$D/root/images/test-recovery.img" dryrun=0 confirm=1 >/dev/null 2>&1
wait_for_state "$D/root" "$D/run" "$D/root/etc/netrec/netrec.conf" error \
    >"$OUT/flash-status-error-real.txt" || {
    echo "gen-flash-fixtures: dd failure never reported error" >&2
    exit 1
}

# ---- 7) legacy flash_* key names (old ctl protocol, kept for compat) ------
sed -e 's/^state=/flash=/' \
    -e 's/^percent=/flash_percent=/' \
    -e 's/^written=/flash_written=/' \
    -e 's/^total=/flash_total=/' \
    -e 's/^speed=/flash_speed=/' \
    -e 's/^image=/flash_image=/' \
    -e 's/^dryrun=/flash_dryrun=/' \
    -e 's/^message=/flash_msg=/' \
    "$OUT/flash-status-running.txt" >"$OUT/flash-status-legacy-running.txt"
printf 'flash_eta=7\n' >>"$OUT/flash-status-legacy-running.txt"

# ---- 8) reboot recovery without any misc partition ------------------------
D=$(mk_case reboot-nomisc 1)
export FAKE_REBOOT_LOG="$D/run/reboot.log"
run_ctl "$D/root" "$D/run" "$D/root/etc/netrec/netrec.conf" reboot recovery \
    >"$OUT/reboot-error-no-misc.stdout.txt" 2>/dev/null
if [ -e "$D/run/reboot.log" ]; then
    echo "gen-flash-fixtures: reboot ran despite missing misc" >&2
    exit 1
fi
unset FAKE_REBOOT_LOG

# ---- 9) rollback-start with a missing backup image ------------------------
D=$(mk_case rollback-missing 1)
run_ctl "$D/root" "$D/run" "$D/root/etc/netrec/netrec.conf" rollback-start \
    >"$OUT/rollback-missing.stdout.txt" 2>/dev/null

# opid is random per run; normalize it so --check stays deterministic
for _f in "$OUT"/flash-status-*.txt; do
    [ -f "$_f" ] || continue
    sed -i 's/^opid=op-[0-9a-f]*$/opid=op-fixture/' "$_f"
done

# ---- compare / install ----------------------------------------------------
FILES="
flash-status-idle.txt
flash-status-running.txt
flash-status-done-dryrun.txt
flash-status-done-real.txt
flash-status-error-dryrun.txt
flash-start-error-missing.stdout.txt
flash-status-error-real.txt
flash-status-cancelled.txt
flash-status-legacy-running.txt
reboot-error-no-misc.stdout.txt
rollback-missing.stdout.txt
"

if [ "$MODE" = "check" ]; then
    PASS=0
    FAIL=0
    for f in $FILES; do
        if [ ! -f "$OUT/$f" ]; then
            echo "FAIL  $f (not produced)"
            FAIL=$((FAIL + 1))
        elif [ ! -f "$FIX/$f" ]; then
            echo "FAIL  $f (missing in fixtures/)"
            FAIL=$((FAIL + 1))
        elif cmp -s "$OUT/$f" "$FIX/$f"; then
            echo "PASS  fixture $f matches real netrec-ctl.sh"
            PASS=$((PASS + 1))
        else
            echo "FAIL  fixture $f is stale:"
            diff -u "$FIX/$f" "$OUT/$f" | sed 's/^/      /'
            FAIL=$((FAIL + 1))
        fi
    done
    echo
    if [ "$FAIL" -eq 0 ]; then
        echo "FLASH FIXTURES OK ($PASS/$PASS from real netrec-ctl.sh)"
        exit 0
    fi
    echo "FLASH FIXTURES FAILED ($PASS passed, $FAIL failed)"
    exit 1
fi

for f in $FILES; do
    cp "$OUT/$f" "$FIX/$f" || exit 1
    echo "wrote $FIX/$f"
done
echo "regenerated $(printf '%s\n' $FILES | wc -l | tr -d ' ') fixtures from real netrec-ctl.sh"
