#!/bin/sh
# netrec-gui.sh — start the touch GUI inside the recovery environment (R15b).
#
# Run from the initramfs init script after netrec-ctl.sh is installed, e.g.:
#     NETREC_GUI_LOG=/cache/nura-gui.log /usr/share/netrec/netrec-gui.sh &
#
# What it does:
#   1. (probe mode only) NETREC_GUI_PROBE=1 detects the touchscreen, prints a
#      report and exits without touching fbcon or starting the GUI.
#   2. unbinds the framebuffer console (fbcon) so kernel/VT messages do not
#      paint over the GUI (best effort, harmless if the sysfs nodes are absent).
#   3. waits for the framebuffer (NETREC_FB_WAIT s) and the touchscreen
#      (NETREC_TOUCH_WAIT s) to appear — the rmi4 driver probes late on
#      msm8998, and the GUI is respawned by /init after network bring-up.
#   4. detects the touchscreen evdev node, in this order:
#        a. NETREC_TOUCH=/dev/input/eventN  (used verbatim, logged as override)
#        b. sysfs /sys/class/input/event*/device/{name,capabilities/abs} +
#           the event node's "dev" major:minor — scored by device name
#           (Synaptics/Touch/rmi4/…) and by the ABS capability bitmap;
#        c. /proc/bus/input/devices  (when sysfs is not mounted);
#        d. /dev/input/by-path/*event*  (last resort, no device names);
#        e. if the chosen /dev/input/eventN node is missing but sysfs knows
#           its major:minor, create it with mknod (a broken /dev/devtmpfs in
#           the initramfs is the failure this guards against).
#      The candidate table, the chosen node and the detection source are
#      written to the log.  When detection fails the full candidate list,
#      mount state, /dev/input listing, /proc/bus/input/devices and the
#      kernel's input-related dmesg lines are logged, and the GUI is started
#      WITHOUT --touch so its built-in evdev ABS probe gets a last chance.
#   5. execs the GUI with the fbdev backend, logging to NETREC_GUI_LOG.
#
# The GUI binary's built-in scanner (platform_fbdev.c ts_open) is the
# fallback: it walks /dev/input/event0..31 and probes EVIOCGABS for ABS_MT/
# ABS axes.  The launcher's job is only to pass a VALIDATED --touch node that
# the binary would not have to guess; when in doubt it passes nothing.
#
# Overrides (all optional):
#   NETREC_GUI_BIN=/usr/bin/netrec-gui      GUI binary
#   NETREC_FB=/dev/fb0                      framebuffer
#   NETREC_TOUCH=/dev/input/event4          force the touch evdev node
#   NETREC_TOUCH_WAIT=20                    touch wait budget (seconds, default 20)
#   NETREC_FB_WAIT=15                       framebuffer wait budget (default 15)
#   NETREC_GUI_LOG=/cache/nura-gui.log      launcher + GUI log
#   NETREC_GUI_ARGS="--touch-rotate 0"      extra GUI arguments
#   NETREC_GUI_PROBE=1                      detection report only, no GUI
#   NETREC_GUI_DEBUG=1                      also log the candidate table on success
#   NETREC_SYSFS_ROOT=/sys NETREC_PROC_ROOT=/proc NETREC_DEV_ROOT=/dev
#                                           alternate roots (host tests/forensics)
#   NETREC_RUN=/tmp/netrec                  runtime dir (flash state, ctl bridge)
set -u

NL='
'
LAUNCHER_VERSION="r15b-2"

BIN="${NETREC_GUI_BIN:-/usr/bin/netrec-gui}"
FB="${NETREC_FB:-/dev/fb0}"
ARGS="${NETREC_GUI_ARGS:-}"
TOUCH="${NETREC_TOUCH:-}"
PROBE="${NETREC_GUI_PROBE:-0}"
DEBUG="${NETREC_GUI_DEBUG:-0}"
TOUCH_WAIT="${NETREC_TOUCH_WAIT:-20}"
FB_WAIT="${NETREC_FB_WAIT:-15}"
SYS_ROOT="${NETREC_SYSFS_ROOT:-/sys}"
PROC_ROOT="${NETREC_PROC_ROOT:-/proc}"
DEV_ROOT="${NETREC_DEV_ROOT:-/dev}"
RUN_DIR="${NETREC_RUN:-/tmp/netrec}"

# detection state (see _detect / _detect_once)
DET_PATH=""
DET_EV=""
DET_NAME=""
DET_SRC=""
DET_SCORE=""
BEST_SCORE=-1
BEST_EV=""
BEST_NAME=""
BEST_DEVS=""
BEST_SRC=""
BEST_EXIST_SCORE=-1
BEST_EXIST_PATH=""
BEST_EXIST_EV=""
BEST_EXIST_NAME=""
BEST_EXIST_SRC=""
CAND_LOG=""
MKNOD_TRIED=""
HAVE_SRC=""

# --- log file -------------------------------------------------------------
# Prefer the persistent /cache log; fall back to /tmp when /cache is not
# mounted (e.g. running on the host or very early in boot).
LOG="${NETREC_GUI_LOG:-/cache/nura-gui.log}"
if ! ( mkdir -p "$(dirname "$LOG")" 2>/dev/null && : >>"$LOG" 2>/dev/null ); then
    LOG="${NETREC_GUI_LOG_FALLBACK:-/tmp/netrec-gui.log}"
    mkdir -p "$(dirname "$LOG")" 2>/dev/null || true
fi

log() {
    printf 'netrec-gui: %s\n' "$*" >>"$LOG" 2>/dev/null || true
    if [ "$PROBE" = 1 ]; then
        printf 'netrec-gui: %s\n' "$*"
    fi
}

_cand() {
    CAND_LOG="${CAND_LOG}touch: candidate $1${NL}"
}

_flush_cands() {
    [ -n "$CAND_LOG" ] || return 0
    printf '%s' "$CAND_LOG" >>"$LOG" 2>/dev/null || true
    if [ "$PROBE" = 1 ]; then
        printf '%s' "$CAND_LOG"
    fi
    CAND_LOG=""
}

# _has_abs <hex-bitmap>: success when any ABS capability bit is set.
# sysfs prints the bitmap as hex, possibly with commas for >32-bit words.
_has_abs() {
    case "$(printf '%s' "$1" | tr -d ' ,')" in
        *[!0]*) return 0 ;;
    esac
    return 1
}

# _name_hint <input-device-name>: sets _HINT (points) and _HINT_WHY.
#   60  touchscreen-like name (case-insensitive)
#   30  generic rmi4 name (may be the touchscreen or another rmi function)
#   -100 known non-touch device (keys, buttons, sensors, radios, ...)
#    0  unknown
_name_hint() {
    _lc=$(printf '%s' "$1" | tr 'A-Z' 'a-z')
    _HINT=0
    _HINT_WHY="no-hint"
    case "$_lc" in
        *synaptics*|*touchscreen*|*touch-panel*|*touch-pad*|*touchpad*|\
        *touch*|*atmel*|*stmfts*|*focaltech*|*ft5*|*ft6*|*goodix*|*himax*|\
        *novatek*|*ili21*|*elan*|*melfas*|*zinitix*|*sec_touch*|*cypress*|*silead*)
            _HINT=60
            _HINT_WHY="touch-name"
            return 0
            ;;
    esac
    case "$_lc" in
        *rmi4*|*rmi-*|*rmi_*)
            _HINT=30
            _HINT_WHY="rmi4-name"
            return 0
            ;;
    esac
    case "$_lc" in
        *key*|*button*|*power*|*pwr*|*resin*|*volume*|*hall*|*gpio*|*headset*|\
        *jack*|*vibrat*|*accel*|*gyro*|*magnet*|*compass*|*proximity*|*light*|\
        *sensor*|*charger*|*battery*|*fuel*|*thermal*|*wifi*|*wlan*|*bluetooth*|\
        *modem*|*vibrator*)
            _HINT=-100
            _HINT_WHY="non-touch-name"
            ;;
    esac
    return 0
}

# _add_candidate <eventN> <name> <abs-state> <sysfs-dev> <source>
#   abs-state: 1 = ABS capability bits present, 0 = none, 9 = unknown
# Scoring: touch name +60, rmi4 name +30, ABS caps +60, ABS unknown +20,
# existing /dev node +5.  A score >= 80 is required to pass --touch.
_add_candidate() {
    _ev=$1
    _name=$2
    _astate=$3
    _devspec=$4
    _src=$5
    _name_hint "$_name"
    if [ "$_HINT" -lt 0 ]; then
        _cand "$_ev name=\"$_name\" excluded ($_HINT_WHY) src=$_src"
        return 0
    fi
    _score=$_HINT
    case "$_astate" in
        1) _score=$((_score + 60)); _abs_s="abs=yes" ;;
        9) _score=$((_score + 20)); _abs_s="abs=unknown" ;;
        *) _abs_s="abs=no" ;;
    esac
    _path="$DEV_ROOT/input/$_ev"
    if [ -e "$_path" ]; then
        _score=$((_score + 5))
        _node_s="node=yes"
        if [ "$_score" -gt "$BEST_EXIST_SCORE" ]; then
            BEST_EXIST_SCORE=$_score
            BEST_EXIST_PATH=$_path
            BEST_EXIST_EV=$_ev
            BEST_EXIST_NAME=$_name
            BEST_EXIST_SRC=$_src
        fi
    else
        _node_s="node=missing"
    fi
    _cand "$_ev name=\"$_name\" $_abs_s $_node_s score=$_score src=$_src"
    if [ "$_score" -gt "$BEST_SCORE" ]; then
        BEST_SCORE=$_score
        BEST_EV=$_ev
        BEST_NAME=$_name
        BEST_DEVS=$_devspec
        BEST_SRC=$_src
    fi
    return 0
}

# _mknode <path> <major:minor>: create a missing evdev node from sysfs info.
_mknode() {
    _mpath=$1
    _mdev=$2
    case " $MKNOD_TRIED " in
        *" $_mpath "*) return 1 ;;
    esac
    MKNOD_TRIED="$MKNOD_TRIED $_mpath"
    _maj=${_mdev%%:*}
    _min=${_mdev#*:}
    case "$_maj" in ''|*[!0-9]*) log "touch: cannot mknod $_mpath (bad sysfs dev '$_mdev')"; return 1 ;; esac
    case "$_min" in ''|*[!0-9]*) log "touch: cannot mknod $_mpath (bad sysfs dev '$_mdev')"; return 1 ;; esac
    mkdir -p "$DEV_ROOT/input" 2>/dev/null || true
    log "touch: $_mpath missing, creating from sysfs dev $_maj:$_min"
    if mknod "$_mpath" c "$_maj" "$_min" 2>/dev/null; then
        log "touch: mknod $_mpath ok"
        return 0
    fi
    log "touch: mknod $_mpath failed (read-only /dev or no CAP_MKNOD)"
    return 1
}

_select_best() {
    DET_PATH=""
    DET_EV=""
    DET_NAME=""
    DET_SRC=""
    DET_SCORE=""
    if [ "$BEST_SCORE" -ge 80 ]; then
        _path="$DEV_ROOT/input/$BEST_EV"
        if [ ! -e "$_path" ] && [ -n "$BEST_DEVS" ]; then
            _mknode "$_path" "$BEST_DEVS"
        fi
        if [ -e "$_path" ]; then
            DET_PATH=$_path
            DET_EV=$BEST_EV
            DET_NAME=$BEST_NAME
            DET_SRC=$BEST_SRC
            DET_SCORE=$BEST_SCORE
            return 0
        fi
        log "touch: preferred candidate $BEST_EV (score=$BEST_SCORE) has no usable node $_path"
    fi
    if [ "$BEST_EXIST_SCORE" -ge 80 ]; then
        DET_PATH=$BEST_EXIST_PATH
        DET_EV=$BEST_EXIST_EV
        DET_NAME=$BEST_EXIST_NAME
        DET_SRC=$BEST_EXIST_SRC
        DET_SCORE=$BEST_EXIST_SCORE
        log "touch: using existing node $DET_PATH instead (score=$DET_SCORE)"
        return 0
    fi
    return 1
}

# _detect_once: gather candidates from sysfs, /proc, by-path; sets BEST*.
_detect_once() {
    BEST_SCORE=-1
    BEST_EV=""
    BEST_NAME=""
    BEST_DEVS=""
    BEST_SRC=""
    BEST_EXIST_SCORE=-1
    BEST_EXIST_PATH=""
    BEST_EXIST_EV=""
    BEST_EXIST_NAME=""
    BEST_EXIST_SRC=""
    CAND_LOG=""
    _have_src=""

    # (b) sysfs: /sys/class/input/event* -> device/{name,capabilities/abs}, dev
    if [ -d "$SYS_ROOT/class/input" ]; then
        for _e in "$SYS_ROOT"/class/input/event*; do
            [ -e "$_e" ] || continue
            _ev=${_e##*/}
            _name=$(cat "$_e/device/name" 2>/dev/null) || _name=""
            _abs=$(cat "$_e/device/capabilities/abs" 2>/dev/null) || _abs=""
            _dev=$(cat "$_e/dev" 2>/dev/null) || _dev=""
            if [ -z "$_abs" ]; then
                _astate=9
            elif _has_abs "$_abs"; then
                _astate=1
            else
                _astate=0
            fi
            [ -n "$_name" ] || _name="unknown"
            _add_candidate "$_ev" "$_name" "$_astate" "$_dev" "sysfs"
            _have_src="sysfs"
        done
    fi

    # (c) /proc/bus/input/devices fallback (sysfs not mounted)
    if [ -z "$_have_src" ] && [ -r "$PROC_ROOT/bus/input/devices" ]; then
        _proc_list=$(awk '
            /^N: Name=/ {
                n = $0
                sub(/^N: Name="/, "", n); sub(/"$/, "", n)
            }
            /^H: Handlers=/ {
                h = $0; sub(/^H: Handlers=/, "", h)
                c = split(h, arr, " ")
                ev = ""
                for (i = 1; i <= c; i++) {
                    if (arr[i] ~ /^event[0-9]+$/) { ev = arr[i]; break }
                }
            }
            /^B: ABS=/ { absv = $0; sub(/^B: ABS=/, "", absv) }
            /^I: Bus=/ {
                if (ev != "") print ev "|" n "|" absv
                n = ""; ev = ""; absv = ""
            }
            END { if (ev != "") print ev "|" n "|" absv }
        ' "$PROC_ROOT/bus/input/devices" 2>/dev/null) || _proc_list=""
        while IFS='|' read -r _ev _name _abs; do
            [ -n "$_ev" ] || continue
            [ -n "$_name" ] || _name="unknown"
            if [ -z "$_abs" ]; then
                _astate=9
            elif _has_abs "$_abs"; then
                _astate=1
            else
                _astate=0
            fi
            _add_candidate "$_ev" "$_name" "$_astate" "" "proc"
            _have_src="proc"
        done <<EOF
$_proc_list
EOF
    fi

    # (d) /dev/input/by-path (no device names; only useful when the symlink
    #     name itself carries a touch hint, e.g. *touchscreen*)
    if [ -z "$_have_src" ]; then
        for _p in "$DEV_ROOT"/input/by-path/*event*; do
            [ -e "$_p" ] || continue
            _t=$(readlink -f "$_p" 2>/dev/null) || _t=""
            [ -n "$_t" ] || continue
            _ev=${_t##*/}
            [ -e "$DEV_ROOT/input/$_ev" ] || continue
            _add_candidate "$_ev" "by-path:${_p##*/}" 9 "" "by-path"
            _have_src="by-path"
        done
    fi
    HAVE_SRC="$_have_src"
    return 0
}

# _diag: dump everything useful when detection failed.
_diag() {
    log "touch: no touchscreen detected within ${TOUCH_WAIT}s"
    log "diag: roots sys=$SYS_ROOT proc=$PROC_ROOT dev=$DEV_ROOT wait=${TOUCH_WAIT}s"
    if [ -r "$PROC_ROOT/cmdline" ]; then
        log "diag: /proc mounted (cmdline readable)"
    else
        log "diag: /proc NOT mounted/unreadable (mount -t proc proc /proc)"
    fi
    if [ -d "$SYS_ROOT/class" ]; then
        log "diag: /sys mounted, /sys/class entries=$(ls "$SYS_ROOT/class" 2>/dev/null | wc -l)"
    else
        log "diag: /sys NOT mounted (mount -t sysfs sysfs /sys)"
    fi
    if [ -d "$DEV_ROOT/input" ]; then
        log "diag: $DEV_ROOT/input: $(ls "$DEV_ROOT/input" 2>/dev/null | tr '\n' ' ')"
    else
        log "diag: $DEV_ROOT/input MISSING (devtmpfs not mounted? mount -t devtmpfs devtmpfs /dev)"
    fi
    log "diag: sysfs input: $(ls "$SYS_ROOT/class/input" 2>/dev/null | tr '\n' ' ')"
    if [ -r "$PROC_ROOT/bus/input/devices" ]; then
        log "diag: /proc/bus/input/devices (N/H/ABS lines, first 24):"
        grep -E '^(N: Name=|H: Handlers=|B: ABS=)' "$PROC_ROOT/bus/input/devices" 2>/dev/null |
            head -n 24 | while IFS= read -r _l; do
                log "diag: | $_l"
            done
    else
        log "diag: /proc/bus/input/devices missing"
    fi
    _dmesg_input=$(dmesg 2>/dev/null | grep -iE 'input:|rmi4|synaptics|touch' | tail -n 12) || _dmesg_input=""
    if [ -n "$_dmesg_input" ]; then
        printf '%s\n' "$_dmesg_input" | while IFS= read -r _l; do
            log "diag: dmesg| $_l"
        done
    else
        log "diag: dmesg input lines: none (dmesg unavailable or no input drivers)"
    fi
    log "touch: starting GUI without --touch (platform_fbdev built-in ABS scan)"
}

# _detect: NETREC_TOUCH override, otherwise poll until timeout.
_detect() {
    DET_PATH=""
    DET_EV=""
    DET_NAME=""
    DET_SRC=""
    DET_SCORE=""
    if [ -n "$TOUCH" ]; then
        DET_PATH=$TOUCH
        DET_EV=${TOUCH##*/}
        DET_NAME="(override)"
        DET_SRC="override"
        DET_SCORE=999
        # Resolve the node under DEV_ROOT so sandboxed tests / alternate
        # devtmpfs roots do not consult the host's real /dev/input.
        _ov_path=$TOUCH
        case "$TOUCH" in
            /dev/input/*)
                [ "$DEV_ROOT" = "/dev" ] ||
                    _ov_path="$DEV_ROOT/input/${TOUCH##*/}" ;;
        esac
        if [ -e "$_ov_path" ]; then
            log "touch: using NETREC_TOUCH=$TOUCH (override, node present)"
        else
            log "touch: using NETREC_TOUCH=$TOUCH (override, WARNING: node missing)"
        fi
        return 0
    fi
    _i=0
    while :; do
        _detect_once
        if _select_best; then
            if [ "$DEBUG" = 1 ] || [ "$PROBE" = 1 ]; then
                _flush_cands
            fi
            log "touch: selected $DET_PATH (name=\"$DET_NAME\" score=$DET_SCORE source=$DET_SRC after ${_i}s)"
            return 0
        fi
        # No name/capability metadata at all, but evdev nodes exist: don't
        # burn the whole wait budget, hand over to the GUI's ABS probe now.
        if [ -z "$HAVE_SRC" ]; then
            for _x in "$DEV_ROOT"/input/event*; do
                if [ -e "$_x" ]; then
                    log "touch: no metadata source (/sys, /proc, by-path); handing off to GUI built-in evdev scan"
                    return 1
                fi
            done
        fi
        [ "$_i" -ge "$TOUCH_WAIT" ] && break
        sleep 1
        _i=$((_i + 1))
    done
    _flush_cands
    _diag
    return 1
}

# --- probe mode: report only, never touch fbcon / never start the GUI ------
if [ "$PROBE" = 1 ]; then
    log "launcher $LAUNCHER_VERSION probe: bin=$BIN fb=$FB touch_wait=${TOUCH_WAIT}s fb_wait=${FB_WAIT}s"
    log "probe: roots sys=$SYS_ROOT proc=$PROC_ROOT dev=$DEV_ROOT"
    if _detect; then
        printf 'PROBE-RESULT: touch=%s name="%s" source=%s score=%s\n' \
            "$DET_PATH" "$DET_NAME" "$DET_SRC" "$DET_SCORE"
        exit 0
    fi
    printf 'PROBE-RESULT: touch=none (GUI will use built-in evdev ABS scan)\n'
    exit 3
fi

mkdir -p "$RUN_DIR" 2>/dev/null || true

log "launcher $LAUNCHER_VERSION starting: bin=$BIN fb=$FB $(date 2>/dev/null)"

# 1) take the framebuffer away from the VT console (fbcon).
#    The kernel vtcon name is "(M) frame buffer device" (with a space), so do
#    not match on a "framebuffer" substring: unbind every vtconsole instead
#    (the dummy console is already unbound and ignores the write).
for _v in "$SYS_ROOT"/class/vtconsole/vtcon*; do
    [ -e "$_v/bind" ] || continue
    _vn=$(cat "$_v/name" 2>/dev/null)
    if echo 0 >"$_v/bind" 2>/dev/null; then
        log "fbcon: unbind $_v name=[$_vn] -> $(cat "$_v/bind" 2>/dev/null)"
    fi
done
# keep the cursor/blinking away even if fbcon stays bound
[ -e "$SYS_ROOT/class/graphics/fbcon/cursor_blink" ] &&
    echo 0 >"$SYS_ROOT/class/graphics/fbcon/cursor_blink" 2>/dev/null

# 1b) wait for the DRM fbdev driver to create /dev/fb0
_i=0
while [ ! -e "$FB" ] && [ "$_i" -lt "$FB_WAIT" ]; do
    sleep 1
    _i=$((_i + 1))
done
if [ -e "$FB" ]; then
    log "fb: $FB present"
else
    log "fb: $FB not present after ${FB_WAIT}s (msm/DRM probe failed?)"
fi

# 2) wait for + detect the touchscreen
_detect || true

# 3) run the GUI
if [ ! -x "$BIN" ]; then
    log "gui: BIN=$BIN missing/not executable; cannot start GUI"
    exit 1
fi
log "gui: starting $BIN backend=shell platform=fbdev touch=${DET_PATH:-none} $(date 2>/dev/null)"

set -- --backend shell --platform fbdev --fb "$FB"
if [ -n "$DET_PATH" ]; then
    set -- "$@" --touch "$DET_PATH"
fi
# shellcheck disable=SC2086  # NETREC_GUI_ARGS is intentionally word-split
exec "$BIN" "$@" $ARGS >>"$LOG" 2>&1
