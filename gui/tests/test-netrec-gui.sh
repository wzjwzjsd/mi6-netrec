#!/bin/sh
# test-netrec-gui.sh — host-side tests for scripts/netrec-gui.sh (R15b).
#
# The launcher runs on the recovery initramfs (busybox ash) and must find the
# rmi4 touchscreen even when /sys or /dev are incomplete.  These tests build
# fake /sys, /proc and /dev trees under tests/.work and run the launcher in
# NETREC_GUI_PROBE=1 mode, so no fb0 / touch hardware is needed.
#
# Run:
#   sh tests/test-netrec-gui.sh                              # host sh
#   NETREC_TEST_BB=/usr/lib/initcpio/busybox sh tests/test-netrec-gui.sh
#                       # run the launcher under BusyBox ash (device shell)
#   NETREC_TEST_BB=<aarch64 busybox.static> \
#   NETREC_TEST_BB_PREFIX=qemu-aarch64-static \
#       sh tests/test-netrec-gui.sh
#                       # run the launcher under the image's aarch64 BusyBox
#   ./build.sh test     # host sh + optional NETREC_TEST_ALT_SH
#
# Exit status: 0 all tests pass, 1 otherwise.
set -u

TESTS_DIR=$(cd "$(dirname "$0")" && pwd)
GUI_DIR=$(cd "$TESTS_DIR/.." && pwd)
LAUNCHER="$GUI_DIR/scripts/netrec-gui.sh"
MIRROR="$GUI_DIR/../tools/nura/netrec-gui.sh"
WORK="$TESTS_DIR/.work"

rm -rf "$WORK"
mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT INT TERM

# The launcher must run under the device shell (busybox ash).  Build a tiny
# wrapper so every test case can invoke it exactly the same way.
if [ -n "${NETREC_TEST_BB:-}" ]; then
    if [ -n "${NETREC_TEST_BB_PREFIX:-}" ]; then
        printf '#!/bin/sh\nexec %s "%s" sh "$@"\n' \
            "$NETREC_TEST_BB_PREFIX" "$NETREC_TEST_BB" >"$WORK/shell"
    else
        printf '#!/bin/sh\nexec "%s" sh "$@"\n' "$NETREC_TEST_BB" >"$WORK/shell"
    fi
else
    printf '#!/bin/sh\nexec sh "$@"\n' >"$WORK/shell"
fi
chmod +x "$WORK/shell"
SH="$WORK/shell"

PASS=0
FAIL=0

ok() {
    PASS=$((PASS + 1))
    printf 'ok   %s\n' "$1"
}

bad() {
    FAIL=$((FAIL + 1))
    printf 'FAIL %s\n' "$1"
    [ -n "${2:-}" ] && printf '     %s\n' "$2"
    return 0
}

contains() { # contains <haystack> <needle> <label>
    case "$1" in
        *"$2"*) ok "$3" ;;
        *) bad "$3" "output missing: $2" ;;
    esac
}

not_contains() {
    case "$1" in
        *"$2"*) bad "$3" "output unexpectedly contains: $2" ;;
        *) ok "$3" ;;
    esac
}

# --- fixture helpers -------------------------------------------------------
mkfx() { # mkfx <name> ; prints fixture dir
    _d="$WORK/$1"
    mkdir -p "$_d/sys/class/input" "$_d/proc/bus/input" "$_d/dev/input" "$_d/bin"
    printf '%s\n' "$_d"
}

ev() { # ev <fx> <eventN> <name> <abshex|-> <major:minor|-> ; no /dev node
    _d=$1
    _ev=$2
    _name=$3
    _abs=$4
    _dev=$5
    mkdir -p "$_d/sys/class/input/$_ev/device/capabilities"
    printf '%s\n' "$_name" >"$_d/sys/class/input/$_ev/device/name"
    if [ "$_abs" != "-" ]; then
        printf '%s\n' "$_abs" >"$_d/sys/class/input/$_ev/device/capabilities/abs"
    fi
    if [ "$_dev" != "-" ]; then
        printf '%s\n' "$_dev" >"$_d/sys/class/input/$_ev/dev"
    fi
}

node() { # node <fx> <eventN> ; create an existing (fake) /dev node
    : >"$1/dev/input/$2"
}

# run_probe <fx> [ENV=VAL ...] -> stdout+stderr, exit status preserved
run_probe() {
    _d=$1
    shift
    env NETREC_GUI_PROBE=1 \
        NETREC_GUI_LOG="$_d/launcher.log" \
        NETREC_SYSFS_ROOT="$_d/sys" \
        NETREC_PROC_ROOT="$_d/proc" \
        NETREC_DEV_ROOT="$_d/dev" \
        "$@" "$SH" "$LAUNCHER" 2>&1
}

# run_normal <fx> <capture> [ENV=VAL ...] -> launcher in normal (exec) mode
run_normal() {
    _d=$1
    _cap=$2
    shift 2
    env NETREC_GUI_LOG="$_d/launcher.log" \
        NETREC_SYSFS_ROOT="$_d/sys" \
        NETREC_PROC_ROOT="$_d/proc" \
        NETREC_DEV_ROOT="$_d/dev" \
        NETREC_FB=/nonexistent/fb0 \
        NETREC_FB_WAIT=0 \
        NETREC_TOUCH_WAIT=1 \
        NETREC_GUI_BIN="$_d/bin/gui" \
        NETREC_CAPTURE="$_cap" \
        "$@" "$SH" "$LAUNCHER" 2>&1
}

fake_gui() { # fake_gui <fx> ; writes argv to $NETREC_CAPTURE
    cat >"$1/bin/gui" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" > "$NETREC_CAPTURE"
EOF
    chmod +x "$1/bin/gui"
}

fake_mknod() { # fake_mknod <fx> ; simulate a successful mknod (host has no CAP_MKNOD)
    cat >"$1/bin/mknod" <<'EOF'
#!/bin/sh
: > "$1"
EOF
    chmod +x "$1/bin/mknod"
}

ABS_TOUCH="6608000000000000,0"

# --- 0. launcher source sanity + copies in sync ---------------------------
if [ -f "$LAUNCHER" ]; then
    ok "launcher exists"
else
    bad "launcher exists" "$LAUNCHER missing"
fi
if "$SH" -n "$LAUNCHER" 2>/dev/null; then
    ok "launcher POSIX sh syntax"
else
    bad "launcher POSIX sh syntax" "shell used by tests: $SH"
fi
if cmp -s "$LAUNCHER" "$MIRROR" 2>/dev/null; then
    ok "gui/scripts and tools/nura launcher copies are identical"
else
    bad "gui/scripts and tools/nura launcher copies are identical" \
        "run: cp gui/scripts/netrec-gui.sh tools/nura/"
fi

# --- 1. sysfs: prefer the Synaptics touch over the rmi4 key input ---------
fx=$(mkfx sysfs)
ev "$fx" event4 "Synaptics S3330" "$ABS_TOUCH" "13:68"
ev "$fx" event5 "rmi4-00.fn1a" "0" "13:69"
node "$fx" event4
node "$fx" event5
out=$(run_probe "$fx")
rc=$?
[ "$rc" -eq 0 ] && ok "sysfs: detection succeeded" || bad "sysfs: detection succeeded" "rc=$rc"
contains "$out" "$fx/dev/input/event4" "sysfs: selected the Synaptics node"
contains "$out" 'name="Synaptics S3330"' "sysfs: matched the capitalised Synaptics name"
not_contains "$out" "selected $fx/dev/input/event5" "sysfs: did not select the rmi4 fn1a key node"
contains "$out" 'candidate event5 name="rmi4-00.fn1a"' "sysfs: logged the rejected candidate"

# --- 2. /proc/bus/input/devices fallback (sysfs not mounted) ---------------
fx=$(mkfx procfallback)
node "$fx" event4
cat >"$fx/proc/bus/input/devices" <<'EOF'
I: Bus=0018 Vendor=0000 Product=0000 Version=0000
N: Name="Synaptics S3330"
P: Phys=
S: Sysfs=/devices/platform/soc/c179000.i2c/i2c-0/0-0020/rmi4-00/input/input4
U: Uniq=
H: Handlers=event4
B: PROP=2
B: EV=b
B: KEY=400 0 0 0 0 0 0 0
B: ABS=6608000

I: Bus=0019 Vendor=0001 Product=0001 Version=0100
N: Name="Volume buttons"
H: Handlers=event2
B: PROP=0
B: EV=3
B: KEY=80000000000000
B: ABS=0
EOF
out=$(run_probe "$fx")
contains "$out" "$fx/dev/input/event4" "proc fallback: selected Synaptics from /proc/bus/input/devices"
contains "$out" "source=proc" "proc fallback: detection source is proc"
contains "$out" 'candidate event2 name="Volume buttons" excluded' "proc fallback: excluded key device"

# --- 3. NETREC_TOUCH override wins over detection -------------------------
fx=$(mkfx override)
ev "$fx" event4 "Synaptics S3330" "$ABS_TOUCH" "13:68"
node "$fx" event4
out=$(run_probe "$fx" NETREC_TOUCH=/dev/input/event7)
contains "$out" "PROBE-RESULT: touch=/dev/input/event7" "override: NETREC_TOUCH used verbatim"
contains "$out" "source=override" "override: source is override"
contains "$out" "WARNING: node missing" "override: missing node is warned about, not hidden"

# --- 4. no touchscreen at all -> probe rc=3 + diagnostics -----------------
fx=$(mkfx notouch)
ev "$fx" event2 "Volume buttons" "0" "13:66"
node "$fx" event2
out=$(run_probe "$fx" NETREC_TOUCH_WAIT=1)
rc=$?
[ "$rc" -eq 3 ] && ok "no touch: probe exit code 3" || bad "no touch: probe exit code 3" "rc=$rc"
contains "$out" "touch=none (GUI will use built-in evdev ABS scan)" "no touch: reports fallback to GUI scan"
contains "$out" "diag: /sys mounted" "no touch: sysfs diagnostics logged"
contains "$out" "diag: /proc/bus/input/devices missing" "no touch: proc diagnostics logged"
contains "$out" 'candidate event2 name="Volume buttons" excluded' "no touch: candidate list logged"
if grep -q 'diag:' "$fx/launcher.log" 2>/dev/null; then
    ok "no touch: diagnostics persisted in the launcher log"
else
    bad "no touch: diagnostics persisted in the launcher log"
fi

# --- 5. late-arriving /dev node is waited for (±20 s budget) --------------
fx=$(mkfx late)
ev "$fx" event4 "Synaptics S3330" "$ABS_TOUCH" "13:68"
( sleep 1; : >"$fx/dev/input/event4" ) &
out=$(run_probe "$fx" NETREC_TOUCH_WAIT=5)
rc=$?
wait 2>/dev/null || true
[ "$rc" -eq 0 ] && ok "wait: found a node that appeared after ~1 s" ||
    bad "wait: found a node that appeared after ~1 s" "rc=$rc"
contains "$out" "$fx/dev/input/event4" "wait: selected the late node"

# --- 6. missing /dev node + sysfs dev -> mknod self-heal ------------------
fx=$(mkfx mknod)
ev "$fx" event4 "Synaptics S3330" "$ABS_TOUCH" "13:68"
fake_mknod "$fx"
out=$(run_probe "$fx" NETREC_TOUCH_WAIT=1 "PATH=$fx/bin:$PATH")
rc=$?
[ "$rc" -eq 0 ] && ok "mknod: missing /dev node healed from sysfs" ||
    bad "mknod: missing /dev node healed from sysfs" "rc=$rc"
contains "$out" "creating from sysfs dev 13:68" "mknod: used the sysfs major:minor"
[ -e "$fx/dev/input/event4" ] && ok "mknod: node file created" || bad "mknod: node file created"

# --- 7. generic rmi4 touch (no Synaptics name) is still selected ----------
fx=$(mkfx rmi4only)
ev "$fx" event5 "rmi4-00.fn12" "$ABS_TOUCH" "13:69"
node "$fx" event5
out=$(run_probe "$fx")
contains "$out" "$fx/dev/input/event5" "rmi4: ABS-capable rmi4 device selected as last resort"

# --- 8. normal mode execs the GUI with --touch + fbdev args ----------------
fx=$(mkfx execargs)
ev "$fx" event4 "Synaptics S3330" "$ABS_TOUCH" "13:68"
node "$fx" event4
fake_gui "$fx"
cap="$WORK/execargs.argv"
run_normal "$fx" "$cap" >/dev/null 2>&1
if [ -f "$cap" ]; then
    args=$(cat "$cap")
    contains "$args" "--backend" "exec: passes --backend"
    contains "$args" "shell" "exec: backend shell"
    contains "$args" "fbdev" "exec: platform fbdev"
    contains "$args" "--touch" "exec: passes --touch when detected"
    contains "$args" "$fx/dev/input/event4" "exec: passes the detected node"
else
    bad "exec: GUI started" "argument capture file missing"
fi

# --- 9. normal mode without touch omits --touch (GUI built-in scan) -------
fx=$(mkfx execnotouch)
ev "$fx" event2 "Volume buttons" "0" "13:66"
node "$fx" event2
fake_gui "$fx"
cap="$WORK/execnotouch.argv"
run_normal "$fx" "$cap" >/dev/null 2>&1
if [ -f "$cap" ]; then
    args=$(cat "$cap")
    not_contains "$args" "--touch" "exec: no --touch when detection failed"
    contains "$args" "fbdev" "exec: fbdev launcher still starts"
else
    bad "exec: GUI started without touch" "argument capture file missing"
fi

# --- 10. NETREC_GUI_DEBUG logs candidates on a successful detection -------
fx=$(mkfx debug)
ev "$fx" event4 "Synaptics S3330" "$ABS_TOUCH" "13:68"
node "$fx" event4
run_probe "$fx" NETREC_GUI_DEBUG=1 >/dev/null 2>&1
if grep -q 'touch: candidate event4' "$fx/launcher.log" 2>/dev/null; then
    ok "debug: candidate table written to the log"
else
    bad "debug: candidate table written to the log"
fi

# --- 11. no metadata (no sysfs/proc) but evdev nodes exist: quick handoff ---
fx=$(mkfx handoff)
node "$fx" event4
_t0=$(date +%s)
out=$(run_probe "$fx")
rc=$?
_t1=$(date +%s)
[ "$rc" -eq 3 ] && ok "handoff: probe exit code 3" || bad "handoff: probe exit code 3" "rc=$rc"
contains "$out" "handing off to GUI built-in evdev scan" \
    "handoff: metadata-less case handed to the GUI scanner"
[ "$((_t1 - _t0))" -le 5 ] && ok "handoff: did not burn the full 20 s wait budget" ||
    bad "handoff: did not burn the full 20 s wait budget" "elapsed=$((_t1 - _t0))s"

# --- summary --------------------------------------------------------------
printf '\n%d tests, %d passed, %d failed  (launcher shell: %s)\n' \
    "$((PASS + FAIL))" "$PASS" "$FAIL" \
    "${NETREC_TEST_BB:-sh}${NETREC_TEST_BB_PREFIX:+ via $NETREC_TEST_BB_PREFIX}"
[ "$FAIL" -eq 0 ]
