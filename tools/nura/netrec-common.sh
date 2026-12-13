#!/bin/sh
# Nura netrec recovery — common helpers (sourced by /init and helpers).
# R13 · task-14 · host-built initramfs. POSIX sh + Alpine busybox only.

PATH=/bin:/sbin:/usr/bin:/usr/sbin
export PATH
umask 022

NETREC_ETC=${NETREC_ETC:-/etc/netrec}
NETREC_RUN=${NETREC_RUN:-/run}
NETREC_LOGFILE=${NETREC_LOGFILE:-nura-netrec.log}
NETREC_DMESG=${NETREC_DMESG:-nura-dmesg.log}
CACHE_DIR=${CACHE_DIR:-/cache}
LOG=${NETREC_LOG:-/tmp/$NETREC_LOGFILE}
DLOG=${NETREC_DLOG:-/tmp/$NETREC_DMESG}
# Prefer the framebuffer/VT console (console=tty1) for on-screen logs; the
# kernel keeps the VT content and fbcon redraws it when the DRM panel comes up.
# Fall back to /dev/console when no VT node exists.
CONSOLE=/dev/tty1
[ -c /dev/tty1 ] || CONSOLE=/dev/console
TTY=/dev/tty1
STATUS=$NETREC_RUN/netrec.status
ONLINE=$NETREC_RUN/netrec.online

# ---- config ---------------------------------------------------------------
# shellcheck disable=SC1091
[ -r "$NETREC_ETC/netrec.conf" ] && . "$NETREC_ETC/netrec.conf"

NETREC_TIMEOUT=${NETREC_TIMEOUT:-150}
NETREC_IFACE=${NETREC_IFACE:-wlan0}
NETREC_IP=${NETREC_IP:-192.168.2.240}
NETREC_PREFIX=${NETREC_PREFIX:-24}
NETREC_GW=${NETREC_GW:-192.168.2.1}
NETREC_DNS=${NETREC_DNS:-192.168.2.1}
NETREC_SSH_PORTS=${NETREC_SSH_PORTS:-"22 2222"}
NETREC_FW_DIR=${NETREC_FW_DIR:-/cache/nura-fw}
NETREC_MISC_FALLBACK=${NETREC_MISC_FALLBACK:-/dev/sda9}
NETREC_CACHE_FALLBACK=${NETREC_CACHE_FALLBACK:-/dev/sda16}
NETREC_MODEM_FALLBACK=${NETREC_MODEM_FALLBACK:-/dev/sde41}

# ---- logging --------------------------------------------------------------
log() {
    _ts=$(date '+%H:%M:%S')
    printf '[%s] %s\n' "$_ts" "$*" >>"$LOG" 2>/dev/null
    [ -w "$CONSOLE" ] && printf '%s\n' "$*" >"$CONSOLE" 2>/dev/null
    return 0
}

log_to_console_only() {
    [ -w "$CONSOLE" ] && printf '%s\n' "$*" >"$CONSOLE" 2>/dev/null
    return 0
}

# stage <code> <text> : record boot stage for status/getty + log
stage() {
    _n=$1
    shift
    printf 'STAGE=%s\nSTAGE_TEXT=%s\n' "$_n" "$*" >"$STATUS" 2>/dev/null
    log "stage $_n: $*"
}

status_set() {
    # status_set KEY VALUE (append/overwrite key in status file)
    _k=$1
    shift
    if grep -q "^$_k=" "$STATUS" 2>/dev/null; then
        sed -i "s|^$_k=.*|$_k=$*|" "$STATUS" 2>/dev/null
    else
        printf '%s=%s\n' "$_k" "$*" >>"$STATUS" 2>/dev/null
    fi
}

# run_capture <cmd...> : run command, append output to LOG, return its status
run_capture() {
    "$@" >>"$LOG" 2>&1
    _rc=$?
    [ "$_rc" -eq 0 ] || log "  ^ command failed (rc=$_rc): $*"
    return $_rc
}

dump_dmesg() {
    dmesg >"$DLOG" 2>/dev/null || true
    if mountpoint -q "$CACHE_DIR" 2>/dev/null; then
        dmesg >"$CACHE_DIR/$NETREC_DMESG" 2>/dev/null || true
    fi
    return 0
}

# switch persistent log to /cache once it is mounted (keep early boot lines)
use_cache_log() {
    if mountpoint -q "$CACHE_DIR" 2>/dev/null; then
        cp -f "$LOG" "$CACHE_DIR/$NETREC_LOGFILE" 2>/dev/null
        LOG="$CACHE_DIR/$NETREC_LOGFILE"
        DLOG="$CACHE_DIR/$NETREC_DMESG"
        log "persistent log -> $LOG"
        return 0
    fi
    return 1
}

# wait_for <seconds> <cmd...>: poll until cmd succeeds, return 0 on success
# net helpers shared by /init and netrec-net.sh helpers
ssh_listening() {
    netstat -lnt 2>/dev/null | grep -Eq ':(22|2222)[[:space:]]'
}
wlan_exists() {
    [ -d "/sys/class/net/${NETREC_IFACE:-wlan0}" ]
}
ip_assigned() {
    ip addr show dev "${NETREC_IFACE:-wlan0}" 2>/dev/null | grep -q "inet ${NETREC_IP:-192.168.2.240}/"
}

wait_for() {
    _timeout=$1
    shift
    _elapsed=0
    while [ "$_elapsed" -lt "$_timeout" ]; do
        if "$@" >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
        _elapsed=$((_elapsed + 1))
    done
    return 1
}

# getprop-ish helpers
first_line() {
    "$@" 2>/dev/null | head -n 1
}

# write a 4 KiB BCB command into a misc partition (or zero it when cmd empty)
# write_bcb <miscdev> [command]
write_bcb() {
    _dev=$1
    _cmd=$2
    _tmp=/tmp/netrec-bcb
    dd if=/dev/zero of="$_tmp" bs=1024 count=4 2>/dev/null || return 1
    if [ -n "$_cmd" ]; then
        printf '%s' "$_cmd" | dd of="$_tmp" bs=1 conv=notrunc 2>/dev/null || return 1
    fi
    dd if="$_tmp" of="$_dev" bs=4096 count=1 conv=notrunc 2>>"$LOG" || return 1
    sync
    return 0
}

# read the BCB command from a misc partition (whitelist-friendly: printable)
read_bcb() {
    dd if="$1" bs=1 count=32 2>/dev/null | tr -d '\000'
}
