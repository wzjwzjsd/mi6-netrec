#!/bin/sh
# Nura netrec recovery — common helpers (sourced by /init and helpers).
# R13 · task-14 · host-built initramfs. POSIX sh + Alpine busybox only.

# Host test hook: NETREC_PATH replaces the initramfs search path (tests put
# fixture binaries such as a fake ip/netstat/wpa_cli first).  On device
# NETREC_PATH is unset, so the behaviour is exactly the R13 PATH below.
PATH=${NETREC_PATH:-/bin:/sbin:/usr/bin:/usr/sbin}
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

# R23: unified with /etc/netrec/netrec.conf (240 s; previously common said 150
# while the config and docs disagreed).  init/netrec-watchdog use this value.
NETREC_TIMEOUT=${NETREC_TIMEOUT:-240}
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
# resolv.conf written by the static-IP paths (host tests point this at a temp
# file; device keeps /etc/resolv.conf)
NETREC_RESOLV_CONF=${NETREC_RESOLV_CONF:-/etc/resolv.conf}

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
# net helpers shared by /init, netrec-net.sh, netrec-watchdog.sh
#
# ssh_listening: any of NETREC_SSH_PORTS (default "22 2222") is listening.
# POSIX loop instead of a bash-style alternation so a configured port list
# (e.g. "22 2222 8022") is honoured too.
ssh_listening() {
    _sl_out=$(netstat -lnt 2>/dev/null) || return 1
    for _sl_p in ${NETREC_SSH_PORTS:-22 2222}; do
        printf '%s\n' "$_sl_out" | grep -Eq ":${_sl_p}[[:space:]]" && return 0
    done
    return 1
}
wlan_exists() {
    [ -d "/sys/class/net/${NETREC_IFACE:-wlan0}" ]
}
ip_assigned() {
    ip addr show dev "${NETREC_IFACE:-wlan0}" 2>/dev/null | grep -q "inet ${NETREC_IP:-192.168.2.240}/"
}
# any usable IPv4 address (a saved Wi-Fi profile may come up via DHCP, so the
# online check cannot require the NETREC_IP literal; link-local 169.254.x is
# not a usable address)
ip_any_assigned() {
    ip addr show dev "${NETREC_IFACE:-wlan0}" 2>/dev/null | awk '
        /inet / {
            split($2, a, "/")
            if (a[1] !~ /^169\.254\./) found = 1
        }
        END { exit !found }'
}

# ---- R27: real online check + clean supplicant restart ---------------------
# 2026-12-17 incident: wlan0 kept its old static IPv4 (192.168.2.240) while
# wpa_supplicant was dead/unassociated.  The old IP-only check therefore
# believed the recovery was still online: the /init supervision loop never
# retried or fell back, and the phone stayed unreachable until a long-press
# power cycle.  "Online" now always means an *associated* interface with a
# usable IPv4 address AND sshd listening; a bare (stale) IP never counts.

# True only when the kernel/nl80211 reports an association on wlan0
# (`iw dev wlan0 link` prints "Connected to <bssid> ...").
netrec_wifi_associated() {
    iw dev "${NETREC_IFACE:-wlan0}" link 2>/dev/null | grep -q 'Connected to'
}

# Any IPv4 address (including link-local) present on wlan0.  Used ONLY to
# detect/flush stale addresses, never as an online signal.
netrec_ipv4_any() {
    ip -4 addr show dev "${NETREC_IFACE:-wlan0}" 2>/dev/null | grep -q 'inet '
}

# The recovery is genuinely usable right now: associated + usable IPv4 + sshd
# listening.  Used by the /init supervision loop and by netrec_is_online().
netrec_online_now() {
    netrec_wifi_associated && ip_any_assigned && ssh_listening
}

# True when the watchdog may disarm (R27):
#   * the ONLINE marker was written (mark_online on the boot path / GUI
#     wifi-connect), OR
#   * the link is really online right now (netrec_online_now).
# The second condition requires all three of association + IPv4 + sshd, so a
# half-up network or a leftover IP can never falsely disarm the watchdog.
netrec_is_online() {
    [ -f "$ONLINE" ] && return 0
    netrec_online_now
}

# Supplicant control directory / binary (host tests and GUI ctl override).
netrec_wpa_ctrl_dir() {
    printf '%s' "${WPA_CTRL_DIR:-${NETREC_RUN:-/run}/wpa_supplicant}"
}

netrec_wpa_cli() {
    wpa_cli -p "$(netrec_wpa_ctrl_dir)" -i "${NETREC_IFACE:-wlan0}" "$@" 2>/dev/null
}

netrec_wpa_ping() {
    netrec_wpa_cli ping 2>/dev/null | grep -q 'PONG'
}

netrec_wpa_state() {
    netrec_wpa_cli status 2>/dev/null |
        awk -F= '$1 == "wpa_state" { print $2; exit }'
}

# Associated according to wpa_supplicant (wpa_state=COMPLETED); iw link is
# only a fallback when wpa_cli has no answer (missing/broken ctrl interface).
netrec_wpa_associated() {
    _nwpa_st=$(netrec_wpa_state)
    if [ -n "$_nwpa_st" ]; then
        [ "$_nwpa_st" = "COMPLETED" ]
        return $?
    fi
    netrec_wifi_associated
}

# Flush every IPv4 address + the default route from wlan0 (a half-dead link
# must not leave a stale address behind).
netrec_flush_ip() {
    _nfi=${NETREC_IFACE:-wlan0}
    ip addr flush dev "$_nfi" 2>>"$LOG"
    ip route del default dev "$_nfi" 2>>"$LOG" || true
    return 0
}

# Stop wpa_supplicant cleanly and remove leftover control sockets.
# 2026-12-17 root cause of the failed restore: the old stop only ran killall
# and immediately started a new supplicant; /run/wpa_supplicant/wlan0 (and
# p2p-dev-wlan0) stayed behind, so the new supplicant refused to start:
#   ctrl_iface exists and seems to be in use - cannot override it
#   Delete '/run/wpa_supplicant/wlan0' manually
netrec_wifi_stop_supplicant() {
    _nws_iface=${NETREC_IFACE:-wlan0}
    _nws_ctrl=$(netrec_wpa_ctrl_dir)
    killall wpa_supplicant >/dev/null 2>&1 || pkill -x wpa_supplicant >/dev/null 2>&1 || true
    _nws_w=0
    while pidof wpa_supplicant >/dev/null 2>&1 && [ "$_nws_w" -lt 5 ]; do
        sleep 1
        _nws_w=$((_nws_w + 1))
    done
    if pidof wpa_supplicant >/dev/null 2>&1; then
        log "wifi: supplicant still alive after 5s -> kill -9"
        killall -9 wpa_supplicant >/dev/null 2>&1 || pkill -9 -x wpa_supplicant >/dev/null 2>&1 || true
        sleep 1
    fi
    for _nws_sock in "$_nws_ctrl/$_nws_iface" "$_nws_ctrl/p2p-dev-$_nws_iface"; do
        if [ -e "$_nws_sock" ]; then
            rm -f "$_nws_sock" 2>/dev/null &&
                log "wifi: removed stale supplicant socket $_nws_sock"
        fi
    done
    rm -f "${NETREC_RUN:-/run}/wpa_supplicant.pid" 2>/dev/null || true
    netrec_flush_ip
    return 0
}

# Start wpa_supplicant with config $1 and wait for its control interface
# (<=5 s).  Caller must have stopped the old process first.
netrec_wifi_start_supplicant() {
    _nwss_conf=$1
    _nwss_bin=${WPA_SUPPLICANT_BIN:-wpa_supplicant}
    _nwss_iface=${NETREC_IFACE:-wlan0}
    [ -r "$_nwss_conf" ] || { log "wifi: supplicant config unreadable: $_nwss_conf"; return 1; }
    command -v "$_nwss_bin" >/dev/null 2>&1 || {
        log "wifi: supplicant binary not found: $_nwss_bin"
        return 1
    }
    ip link set "$_nwss_iface" up 2>>"$LOG"
    "$_nwss_bin" -B -Dnl80211 -i "$_nwss_iface" -c "$_nwss_conf" \
        -P "${NETREC_RUN:-/run}/wpa_supplicant.pid" >>"$LOG" 2>&1
    _nwss_w=0
    while [ "$_nwss_w" -lt 5 ]; do
        netrec_wpa_ping && return 0
        sleep 1
        _nwss_w=$((_nwss_w + 1))
    done
    netrec_wpa_ping
}

# Wait up to $1 seconds for wpa_state=COMPLETED (or iw link "Connected to"),
# with one `wpa_cli reassociate` retry after WIFI_ASSOC_REASSOC_AT seconds
# (default 10; must be smaller than the timeout).
netrec_wifi_wait_assoc() {
    _nww_to=${1:-${WIFI_ASSOC_TIMEOUT:-20}}
    _nww_at=${WIFI_ASSOC_REASSOC_AT:-10}
    _nww_el=0
    _nww_reassoc=0
    while [ "$_nww_el" -lt "$_nww_to" ]; do
        if netrec_wpa_associated; then
            log "wifi: associated after ${_nww_el}s: $(iw dev "${NETREC_IFACE:-wlan0}" link 2>/dev/null | tr '\n' ' ' | cut -c1-200)"
            return 0
        fi
        if [ "$_nww_reassoc" = "0" ] && [ "$_nww_el" -ge "$_nww_at" ]; then
            _nww_reassoc=1
            log "wifi: not associated after ${_nww_el}s, one reassociate retry"
            netrec_wpa_cli reassociate >/dev/null 2>&1 || true
        fi
        sleep 1
        _nww_el=$((_nww_el + 1))
    done
    netrec_wpa_associated
}

# ---- R28: non-destructive Wi-Fi helpers -----------------------------------
# 2026-12-17 device evidence: killing/restarting a live wpa_supplicant (or
# dynamically add_network/select_network) crashes the ath10k/WCN3990 firmware
# (ath10k_snoc: firmware crashed!, WMI -108).  The only safe connect path is
# to persist a profile and reboot recovery; once booted, associate ONCE with
# the saved config.  A live supplicant must never be killed just to retry.

netrec_apply_static_ip() {
    _nfi=${NETREC_IFACE:-wlan0}
    log "wifi: configure static IP $NETREC_IP/$NETREC_PREFIX gw $NETREC_GW"
    ip addr flush dev "$_nfi" 2>>"$LOG" || true
    ip route del default dev "$_nfi" 2>>"$LOG" || true
    ip addr add "$NETREC_IP/$NETREC_PREFIX" dev "$_nfi" 2>>"$LOG" || return 1
    ip link set "$_nfi" up 2>>"$LOG" || true
    ip route add default via "$NETREC_GW" dev "$_nfi" 2>>"$LOG" ||
        ip route replace default via "$NETREC_GW" dev "$_nfi" 2>>"$LOG" || return 1
    printf 'nameserver %s\n' "$NETREC_DNS" >"${NETREC_RESOLV_CONF:-/etc/resolv.conf}" 2>/dev/null || true
    # Keep the R27 log token that supervision tests and field logs grep for.
    log "wifi: IP $NETREC_IP/$NETREC_PREFIX up, gw $NETREC_GW"
    return 0
}

# Start the supplicant once with $1.  A live supplicant is kept (only a
# reassociate is sent); stale ctrl sockets are removed only when no process is
# alive, since that is a boot-time cleanup and touches no firmware state.
netrec_wifi_start_once() {
    _nwso_conf=$1
    _nwso_bin=${WPA_SUPPLICANT_BIN:-wpa_supplicant}
    _nwso_iface=${NETREC_IFACE:-wlan0}
    _nwso_ctrl=$(netrec_wpa_ctrl_dir)
    [ -r "$_nwso_conf" ] || { log "wifi: config unreadable: $_nwso_conf"; return 1; }
    command -v "$_nwso_bin" >/dev/null 2>&1 || {
        log "wifi: supplicant binary not found: $_nwso_bin"; return 1;
    }
    if netrec_wpa_ping; then
        if [ "${NETREC_WIFI_BOOT_FALLBACK:-0}" = "1" ] &&
           ! netrec_wpa_associated; then
            # Boot-only exception: the saved profile never associated, so
            # there is no live link to break.  Ask the daemon to terminate
            # gracefully and clean its sockets before starting the default.
            # Runtime/supervision paths never set this flag.
            log "wifi: boot fallback from UNASSOCIATED profile -> graceful terminate (no link to lose)"
            netrec_wpa_cli terminate >/dev/null 2>&1 || true
            _nwso_t=0
            while netrec_wpa_ping && [ "$_nwso_t" -lt 5 ]; do
                sleep 1
                _nwso_t=$((_nwso_t + 1))
            done
        else
            log "wifi: supplicant already running - keeping it (R28 non-destructive)"
            return 0
        fi
    fi
    for _nwso_sock in "$_nwso_ctrl/$_nwso_iface" \
                      "$_nwso_ctrl/p2p-dev-$_nwso_iface"; do
        [ -e "$_nwso_sock" ] || continue
        rm -f "$_nwso_sock" 2>/dev/null &&
            log "wifi: removed stale supplicant socket $_nwso_sock"
    done
    ip link set "$_nwso_iface" up 2>>"$LOG"
    log "wifi: start supplicant once with $_nwso_conf"
    "$_nwso_bin" -B -Dnl80211 -i "$_nwso_iface" -c "$_nwso_conf" \
        -P "${NETREC_RUN:-/run}/wpa_supplicant.pid" >>"$LOG" 2>&1
    _nwso_w=0
    while [ "$_nwso_w" -lt 5 ]; do
        netrec_wpa_ping && return 0
        sleep 1
        _nwso_w=$((_nwso_w + 1))
    done
    netrec_wpa_ping
}

# Ask a LIVE supplicant to retry its current (default) network.  Never kill or
# restart it.  Returns 0 only when wpa_state reaches COMPLETED.
netrec_wifi_retry_live() {
    _nwrl_to=${1:-${WIFI_ASSOC_TIMEOUT:-20}}
    _nwso_dummy="" # keep names unique across POSIX sh (no local keyword)
    netrec_wpa_cli enable_network 0 >/dev/null 2>&1 || true
    netrec_wpa_cli select_network 0 >/dev/null 2>&1 || true
    netrec_wpa_cli reassociate >/dev/null 2>&1 || true
    netrec_wifi_wait_assoc "$_nwrl_to"
}

# Resolve the misc partition using the same priority as netrec-ctl:
# /run/netrec.devs DEV_MISC -> MISC_PART_DEV -> MISC_PART -> well-known paths
# -> 4 MiB sysfs scan -> NETREC_MISC_FALLBACK.
netrec_misc_dev() {
    _nmd_devs=${NETREC_DEVS_FILE:-${NETREC_RUN:-/run}/netrec.devs}
    _nmd_cache=""
    if [ -r "$_nmd_devs" ]; then
        # shellcheck disable=SC1090
        . "$_nmd_devs"
        _nmd_cache=${DEV_CACHE:-}
    fi
    for _nmd_c in "${DEV_MISC:-}" "${MISC_PART_DEV:-}" "${MISC_PART:-}" \
                  /dev/block/by-name/misc /dev/block/bootdevice/by-name/misc \
                  /dev/disk/by-partlabel/misc; do
        [ -n "$_nmd_c" ] || continue
        [ -e "$_nmd_c" ] || continue
        [ -d "$_nmd_c" ] && continue
        _nmd_sz=""
        _nmd_name=${_nmd_c##*/}
        for _nmd_base in "${NETREC_SYS_BLOCK:-/sys/class/block}" /sys/class/block; do
            if [ -r "$_nmd_base/$_nmd_name/size" ]; then
                _nmd_sz=$(cat "$_nmd_base/$_nmd_name/size" 2>/dev/null)
                break
            fi
        done
        if [ -z "$_nmd_sz" ] || [ "$_nmd_sz" = "8192" ]; then
            printf '%s' "$_nmd_c"
            return 0
        fi
    done
    _nmd_lun=""
    case "$_nmd_cache" in
        sd*[0-9]) _nmd_lun=$(printf '%s' "${_nmd_cache##*/}" | sed 's/[0-9][0-9]*$//') ;;
    esac
    for _nmd_base in "${NETREC_SYS_BLOCK:-/sys/class/block}" /sys/class/block; do
        for _nmd_blk in "$_nmd_base"/sd*[0-9]*; do
            [ -r "$_nmd_blk/size" ] || continue
            [ "$(cat "$_nmd_blk/size" 2>/dev/null)" = "8192" ] || continue
            _nmd_name=${_nmd_blk##*/}
            if [ -n "$_nmd_lun" ]; then
                case "$_nmd_name" in "$_nmd_lun"[0-9]*) ;; *) continue ;; esac
            fi
            _nmd_c=/dev/$_nmd_name
            [ -e "$_nmd_c" ] || continue
            printf '%s' "$_nmd_c"
            return 0
        done
    done
    [ -n "${NETREC_MISC_FALLBACK:-}" ] && [ -e "$NETREC_MISC_FALLBACK" ] &&
        printf '%s' "$NETREC_MISC_FALLBACK" && return 0
    return 1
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

# ---- R28: /init steady-state supervision (non-destructive) -----------------
# One step of the network supervision loop, split out of /init so the host
# tests exercise exactly the code that runs on the device.
#
# State (globals, initialised by /init):
#   NETREC_SUPERVISE_LOST      accumulated seconds without a real online link
#   NETREC_SUPERVISE_RETRIED   0/1: the 60 s default-Wi-Fi retry already ran
# Env overrides (seconds): NETREC_SUPERVISE_INTERVAL (30),
#   NETREC_SUPERVISE_RETRY_AFTER (60), NETREC_SUPERVISE_FALLBACK_AFTER (180),
#   NETREC_SUPERVISE_RETRY_TIMEOUT (60).
#
# Not online (netrec_online_now):
#   * unassociated wlan0 that still carries a stale IPv4 -> flush it (and log);
#   * at >= 60 s  -> non-destructive retry: keep a live supplicant and only
#     enable/select the default network + reassociate; if it is absent, start
#     it ONCE with the default config.  Never kill/restart a live supplicant.
#   * at >= 180 s -> clear the misc BCB and reboot -f into Android.
# Returns 0 to keep supervising; returns 1 after the Android fallback was
# triggered (only reached if `reboot -f` unexpectedly returns).
netrec_supervision_tick() {
    _nst_interval=${NETREC_SUPERVISE_INTERVAL:-30}
    _nst_retry_after=${NETREC_SUPERVISE_RETRY_AFTER:-60}
    _nst_fallback_after=${NETREC_SUPERVISE_FALLBACK_AFTER:-180}
    _nst_retry_timeout=${NETREC_SUPERVISE_RETRY_TIMEOUT:-60}
    _nst_lost=${NETREC_SUPERVISE_LOST:-0}
    _nst_retried=${NETREC_SUPERVISE_RETRIED:-0}

    if netrec_online_now; then
        if [ "$_nst_lost" -gt 0 ]; then
            log "supervision: online restored after ${_nst_lost}s (wlan0 associated + IPv4 + sshd)"
        fi
        NETREC_SUPERVISE_LOST=0
        NETREC_SUPERVISE_RETRIED=0
        return 0
    fi

    # A stale IPv4 on an unassociated wlan0 is exactly what fooled the old
    # IP-only supervision check; flush it so nothing mistakes it for online.
    if ! netrec_wifi_associated && netrec_ipv4_any; then
        _nst_stale=$(ip -4 addr show dev "${NETREC_IFACE:-wlan0}" 2>/dev/null |
            awk '/inet /{print $2; exit}')
        log "supervision: wlan0 not associated but still has stale IPv4 ${_nst_stale:-?} -> flush"
        netrec_flush_ip
    fi

    _nst_lost=$((_nst_lost + _nst_interval))
    log "supervision: NOT online for ${_nst_lost}s (assoc=$(netrec_wifi_associated && echo yes || echo no) ipv4=$(ip_any_assigned && echo yes || echo no) ssh=$(ssh_listening && echo yes || echo no))"

    if [ "$_nst_lost" -ge "$_nst_retry_after" ] && [ "$_nst_retried" = "0" ]; then
        _nst_retried=1
        log "supervision: ${_nst_lost}s >= ${_nst_retry_after}s -> retrying default Wi-Fi config (non-destructive)"
        _nst_conf="${NETREC_ETC:-/etc/netrec}/wpa_supplicant.conf"
        if netrec_wpa_ping; then
            # R28 P0: NEVER kill/restart a live supplicant.  Firmware crashes
            # on wlan0 down / supplicant restart; ask the running daemon to
            # re-associate its default network instead.
            # If the live daemon already sits on a non-zero network id, only
            # ask it to reassociate: selecting another vdev/network at runtime
            # is exactly what crashed the WCN3990 firmware in device tests.
            _nst_curid=$(netrec_wpa_cli status 2>/dev/null |
                awk -F= '/^id=/{print $2; exit}')
            if [ -n "$_nst_curid" ] && [ "$_nst_curid" != "0" ]; then
                log "supervision: supplicant alive (id=$_nst_curid) -> reassociate only (no network switch)"
                netrec_wpa_cli reassociate >/dev/null 2>&1 || true
            else
                log "supervision: supplicant alive -> enable/select default network + reassociate (no kill/restart)"
                netrec_wpa_cli enable_network 0 >/dev/null 2>&1 || true
                netrec_wpa_cli select_network 0 >/dev/null 2>&1 || true
                netrec_wpa_cli reassociate >/dev/null 2>&1 || true
            fi
            if netrec_wifi_wait_assoc "$_nst_retry_timeout"; then
                netrec_online_now || netrec_apply_static_ip || true
                log "supervision: live supplicant reassociated (no firmware reset)"
            else
                log "supervision: live supplicant reassociate failed (assoc=$(netrec_wpa_associated && echo yes || echo no))"
            fi
        else
            log "supervision: supplicant absent -> start once with default config (no kill)"
            if netrec_wifi_start_once "$_nst_conf" &&
               netrec_wifi_wait_assoc "$_nst_retry_timeout"; then
                netrec_online_now || netrec_apply_static_ip || true
                log "supervision: default Wi-Fi started once and associated"
            else
                log "supervision: default Wi-Fi retry returned 1"
            fi
        fi
    fi

    if [ "$_nst_lost" -ge "$_nst_fallback_after" ]; then
        log "supervision: NOT online for ${_nst_lost}s >= ${_nst_fallback_after}s -> fallback to Android (clear misc BCB + reboot -f)"
        _nst_misc=$(netrec_misc_dev 2>/dev/null) || _nst_misc="${DEV_MISC:-$NETREC_MISC_FALLBACK}"
        if [ -b "$_nst_misc" ]; then
            if write_bcb "$_nst_misc" ""; then
                log "supervision: misc BCB cleared on $_nst_misc (bootloader picks normal boot)"
            else
                log "supervision: WARN cannot clear misc BCB on $_nst_misc"
            fi
        else
            log "supervision: misc device '$_nst_misc' missing -> plain reboot (may re-enter recovery)"
        fi
        sync
        sleep 1
        log "supervision: reboot -f"
        reboot -f
        log "supervision: reboot -f returned, retrying once"
        sleep 3
        reboot -f
        return 1
    fi

    NETREC_SUPERVISE_LOST=$_nst_lost
    NETREC_SUPERVISE_RETRIED=$_nst_retried
    return 0
}
