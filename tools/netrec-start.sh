#!/sbin/sh
# =============================================================================
# netrec-start.sh — orchestrator started by the injected `netrec_start` service
#
# The lead-provided init fragment (artifacts/netrec-init.rc) does two things:
#   * `on fs`  : mounts system/modem/persist/cache and prepares
#                /vendor/firmware/wlan/qca_cld + wlan_mac.bin symlink
#                (must happen before modem PIL requests firmware from
#                 /firmware/image/, see artifacts/pstore-console.txt)
#   * `on boot`: starts netrec_rmt_storage / netrec_tftp / netrec_cnss
#                (stock binaries from the mounted system partition) and
#                this orchestrator (netrec_start, oneshot)
#
# This script joins that with R3's /sbin/wifi-load-recovery.sh:
#   1) lock so only ONE instance ever runs (the init fragment also carries a
#      root-only fallback service that starts this same script; the loser exits)
#   2) wait until the firmware files are visible under /firmware/image/
#   3) for rmt_storage / tftp_server / cnss-daemon: if the init-started
#      instance is not running yet, start it (from /system/vendor/bin, else
#      from the injected /sbin/netrec/bin copy)
#   4) run /sbin/wifi-load-recovery.sh with MODEM_HELPERS=0 so it does NOT
#      start a second copy of those daemons (mounts/insmod inside that script
#      are already idempotent: it checks /proc/mounts and /proc/modules)
#
# Log: /tmp/netrec-start.log ; wifi script log: /tmp/wifi.log
# =============================================================================
set -u

LOG=/tmp/netrec-start.log
WIFI_STATUS=/tmp/wifi.status
LOCK=/tmp/netrec-start.lock
WAIT_FW=${WAIT_FW:-20}

mkdir -p /tmp 2>/dev/null

log() { echo "[$(date 2>/dev/null || echo +T)] $*" >>"$LOG" 2>/dev/null; }

# ---- 0. one instance only --------------------------------------------------
if ! mkdir "$LOCK" 2>/dev/null; then
    # another instance is already running (or finished) -> do nothing
    exit 0
fi
trap 'rmdir "$LOCK" 2>/dev/null' EXIT INT TERM

: >"$LOG" 2>/dev/null
log "=== netrec-start.sh $(date 2>/dev/null) ==="
log "cmdline: $(cat /proc/cmdline 2>/dev/null)"

if grep -q '^RESULT=0' "$WIFI_STATUS" 2>/dev/null; then
    log "wifi already up (RESULT=0 in $WIFI_STATUS) -> skip"
    exit 0
fi

# ---- 1. wait for the firmware mount (done by init `on fs`) ------------------
n=0
while [ ! -e /firmware/image/wlanmdsp.mbn ] && [ "$n" -lt "$WAIT_FW" ]; do
    sleep 1
    n=$((n + 1))
done
if [ -e /firmware/image/wlanmdsp.mbn ]; then
    log "firmware visible: /firmware/image/wlanmdsp.mbn"
else
    log "WARN: /firmware/image/wlanmdsp.mbn not visible after ${WAIT_FW}s"
    log "      mounts: $(grep -E ' /(firmware|system|persist|cache) ' /proc/mounts 2>/dev/null | tr '\n' ';')"
fi

# ---- 2. make sure the WLAN support daemons are running ---------------------
# The init fragment starts them from /system/vendor/bin/* (system partition).
# Fall back to the injected copies under /sbin/netrec/bin if that failed.
start_helper() { # $1 = process name, $2 = system path
    name=$1
    sysbin=$2
    if pidof "$name" >/dev/null 2>&1; then
        log "$name already running (pid $(pidof "$name" 2>/dev/null))"
        return 0
    fi
    for cand in "$sysbin" "/sbin/netrec/bin/$name"; do
        if [ -x "$cand" ]; then
            log "starting $cand"
            case "$name" in
                cnss-daemon) "$cand" -n -l >>"$LOG" 2>&1 & ;;
                *)           "$cand"      >>"$LOG" 2>&1 & ;;
            esac
            return 0
        fi
    done
    log "WARN: no executable for $name (looked at $sysbin and /sbin/netrec/bin/$name)"
    return 1
}

start_helper rmt_storage /system/vendor/bin/rmt_storage
start_helper tftp_server /system/vendor/bin/tftp_server
start_helper cnss-daemon /system/vendor/bin/cnss-daemon
sleep 2

# ---- 3. hand over to R3's wifi loader --------------------------------------
log "running /sbin/wifi-load-recovery.sh with MODEM_HELPERS=0"
if [ -x /sbin/wifi-load-recovery.sh ] || [ -f /sbin/wifi-load-recovery.sh ]; then
    MODEM_HELPERS=0 sh /sbin/wifi-load-recovery.sh >>"$LOG" 2>&1
    rc=$?
else
    log "FATAL: /sbin/wifi-load-recovery.sh missing"
    rc=127
fi
log "wifi-load-recovery.sh rc=$rc"
log "status: $(cat "$WIFI_STATUS" 2>/dev/null | tr '\n' ' ')"
exit "$rc"
