#!/bin/sh
# netrec-wifi.sh — Nura netrec recovery Wi-Fi scan/connect/disconnect/status
# backend (R17; R28 = save profile + recovery reboot).  Sourced by:
#   * /usr/share/netrec/netrec-ctl.sh  (GUI bridge, an install of
#     tools/nura/gui-netrec-ctl.sh) — the touch GUI only calls that script;
#   * /etc/netrec/netrec-net.sh        (boot bring-up: uses a saved profile);
#   * tools/nura/tests/test-wifi.sh    (host unit tests, fake PATH fixtures).
#
# The file is a *library*: sourcing it has no side effects.  All public
# functions are POSIX sh + busybox tools only (no bashisms, no `local`).
#
# Public API
#   wifi_scan                     scan APs, write $WIFI_RUN/wifi.scan.state +
#                                 .results, print the netrec-ctl protocol lines
#   wifi_connect <ssid> <sec> [psk]
#                                 R28: same SSID as the live association ->
#                                 immediate ok (no scan, no supplicant change,
#                                 no reboot); different SSID -> validate and
#                                 save /cache/nura-wifi.conf, write misc
#                                 boot-recovery, sync, `reboot -f`, print
#                                 "wifi-connect|ok|reboot=1".  The next recovery
#                                 boot associates once from the saved profile.
#   wifi_disconnect               remove the saved profile, write misc
#                                 boot-recovery, sync, `reboot -f` back to the
#                                 default config; print "wifi-disconnect|ok|reboot=1"
#   wifi_status                   print the one-line wifi-status protocol record
#   wifi_saved_conf_path          echo /cache/nura-wifi.conf if a usable saved
#                                 profile exists (used by netrec-net.sh)
# Helper API used by netrec-net.sh (saved-profile boot path)
#   wifi_apply_dhcp               flush IP, run udhcpc, verify a lease
#   wifi_apply_static             flush IP, apply NETREC_IP/prefix/gw/dns
#   wifi_has_ip                   true when the interface has a non-link-local IP
#
# netrec-ctl protocol (stable, see docs/wifi-gui.md)
#   wifi-scan:
#     wifi|<ssid>|<signal_dbm>|<signal_pct>|<security>|<freq_mhz>|<connected:0|1>
#     ... one line per AP, strongest first ...
#     wifi-scan|done|count=<N>
#     wifi-scan|fail|error=<token>            (on failure)
#   wifi-status:
#     wifi-status|connected=0|1|ssid=<...>|ip=<...>|gw=<...>|signal=<pct>
#   wifi-connect:
#     wifi-connect|ok|ssid=<...>|ip=<...>          (same SSID, already online)
#     wifi-connect|ok|reboot=1                     (saved + rebooting)
#     wifi-connect|fail|error=<token>
#   wifi-disconnect:
#     wifi-disconnect|ok|reboot=1
#     wifi-disconnect|fail|error=<token>
#   security in {OPEN,WEP,WPA,WPA2,WPA2/WPA3,WPA3}; signal_pct maps
#   -90 dBm .. -30 dBm to 0 .. 100 (clamped).
#
# State files (written below $WIFI_RUN, the GUI bridge sets it to its $RUN):
#   wifi.scan.state:  state=scanning|done|failed, count=<N>, error=<token>
#   wifi.state:       state=connecting|connected|failed|disconnected,
#                     ssid=, error=, ip=, security=, ip_source=dhcp|static
# Both are tiny key=value files rewritten on every transition.
#
# Environment overrides (defaults in _nw_init; host tests set all of them):
#   WIFI_IFACE=wlan0               interface
#   WIFI_RUN=/run                  state/pid/scratch dir (ctl: /tmp/netrec)
#   WIFI_SYSFS_ROOT=/sys           used for the "does wlan0 exist" check
#   WPA_CTRL_DIR=/run/wpa_supplicant
#   WPA_SUPPLICANT_BIN=wpa_supplicant
#   WIFI_CACHE_CONF=/cache/nura-wifi.conf   saved profile (chmod 600)
#   NETREC_CONF=/etc/netrec/netrec.conf     static-IP fallback values
#   WIFI_RESOLV_CONF=/etc/resolv.conf
#   WIFI_LOG=/cache/nura-wifi.log (or /tmp/nura-wifi.log)
#   WIFI_SAVE_CONFIG=1             0 = never persist the profile
#   NETREC_DEVS_FILE=/run/netrec.devs  discovery file with DEV_MISC (preferred)
#   MISC_PART_DEV / MISC_PART  misc partition overrides from netrec.conf
#   NETREC_MISC_FALLBACK=/dev/sda9     last-resort misc device
#   NETREC_SYS_BLOCK=/sys/class/block sysfs root used to size-check misc
#   WIFI_REBOOT_BIN=reboot            command used for `reboot -f` (test hook)
#   WIFI_REBOOT_SCRIPT=               optional sh script run instead of reboot
#   WIFI_BOOT_CMD=boot-recovery       BCB command written to misc before reboot
#   WIFI_ASSOC_TIMEOUT=20             boot-path association timeout (netrec-net)
#   WIFI_POLL_INTERVAL=1              seconds between status polls
#   NETREC_ONLINE=/run/netrec.online  ONLINE marker path written on success;
#                                  $ONLINE (from netrec-common.sh) wins if set.
#                                  The GUI ctl runs this library without
#                                  netrec-common.sh and with WIFI_RUN=/tmp/netrec,
#                                  so the device default is the canonical
#                                  /run/netrec.online, not $WIFI_RUN/netrec.online.
#   WIFI_SCAN_WAIT=4               seconds to wait for wpa_cli scan_results
#   WIFI_SCAN_BUDGET=15            hard scan budget (seconds)
#   WIFI_IW_SCAN_TIMEOUT=10        fallback `iw scan` timeout (seconds)
#   WIFI_DHCP_TRIES=5              udhcpc -t value
#   WIFI_DHCP_PAUSE=2              udhcpc -T value (seconds between tries)
#
# The scan prefers `wpa_cli scan_results` (tab separated, flags carry the
# security type) and falls back to parsing `iw dev <if> scan` BSS blocks.
#
# R28 connect flow (2026-12-17 device evidence: switching Wi-Fi at runtime
# crashes ath10k/WCN3990 — kill/restart supplicant, ip link down and dynamic
# add_network/select_network all produce "firmware crashed!" + WMI -108):
#   1. if the target SSID is already associated -> write ONLINE + state=connected
#      and return immediately; never scan, never touch the supplicant;
#   2. otherwise validate the arguments and atomically write /cache/nura-wifi.conf
#      (valid wpa_supplicant config, chmod 600; OPEN=key_mgmt NONE;
#      WPA2=psk+key_mgmt WPA-PSK; quotes/backslashes escaped);
#   3. write wifi.state=connecting, write `boot-recovery` to the first 4 KiB of
#      the misc partition, sync and `reboot -f`; the ctl caller gets
#      "wifi-connect|ok|reboot=1" immediately;
#   4. on the next recovery boot netrec-net.sh associates ONCE from the saved
#      profile; HOME SSIDs (NETREC_STATIC_SSIDS) use the static .240 address,
#      other APs use DHCP with a static fallback; bad profiles are quarantined.
# No runtime supplicant restart exists in this library any more; the 60s /init
# retry in netrec-common.sh is non-destructive as well.

# ---------------------------------------------------------------------------
# defaults / init
# ---------------------------------------------------------------------------
_nw_init() {
    WIFI_IFACE=${WIFI_IFACE:-${NETREC_IFACE:-wlan0}}
    WIFI_RUN=${WIFI_RUN:-${NETREC_RUN:-/run}}
    WIFI_SYSFS_ROOT=${WIFI_SYSFS_ROOT:-/sys}
    WPA_CTRL_DIR=${WPA_CTRL_DIR:-/run/wpa_supplicant}
    WPA_SUPPLICANT_BIN=${WPA_SUPPLICANT_BIN:-wpa_supplicant}
    WIFI_CACHE_CONF=${WIFI_CACHE_CONF:-/cache/nura-wifi.conf}
    NETREC_CONF=${NETREC_CONF:-${NETREC_ETC:-/etc/netrec}/netrec.conf}
    WIFI_RESOLV_CONF=${WIFI_RESOLV_CONF:-${NETREC_RESOLV_CONF:-/etc/resolv.conf}}
    WIFI_SAVE_CONFIG=${WIFI_SAVE_CONFIG:-1}
    WIFI_ASSOC_TIMEOUT=${WIFI_ASSOC_TIMEOUT:-20}
    WIFI_POLL_INTERVAL=${WIFI_POLL_INTERVAL:-1}
    WIFI_REBOOT_BIN=${WIFI_REBOOT_BIN:-reboot}
    WIFI_BOOT_CMD=${WIFI_BOOT_CMD:-boot-recovery}
    NETREC_DEVS_FILE=${NETREC_DEVS_FILE:-/run/netrec.devs}
    NETREC_SYS_BLOCK=${NETREC_SYS_BLOCK:-${WIFI_SYSFS_ROOT:-/sys}/class/block}
    WIFI_SCAN_WAIT=${WIFI_SCAN_WAIT:-4}
    WIFI_SCAN_BUDGET=${WIFI_SCAN_BUDGET:-15}
    WIFI_IW_SCAN_TIMEOUT=${WIFI_IW_SCAN_TIMEOUT:-10}
    WIFI_DHCP_TRIES=${WIFI_DHCP_TRIES:-5}
    WIFI_DHCP_PAUSE=${WIFI_DHCP_PAUSE:-2}
    if [ -z "${WIFI_LOG:-}" ]; then
        if [ -d /cache ] && [ -w /cache ]; then
            WIFI_LOG=/cache/nura-wifi.log
        else
            WIFI_LOG=/tmp/nura-wifi.log
        fi
    fi
    mkdir -p "$WIFI_RUN" 2>/dev/null || true
    # static-IP fallback values (also sets NETREC_* when called from a plain
    # shell; netrec-net.sh has already sourced the same file, harmless)
    if [ -r "$NETREC_CONF" ]; then
        # shellcheck disable=SC1090
        . "$NETREC_CONF"
    fi
    NETREC_IP=${NETREC_IP:-192.168.2.240}
    NETREC_PREFIX=${NETREC_PREFIX:-24}
    NETREC_GW=${NETREC_GW:-192.168.2.1}
    NETREC_DNS=${NETREC_DNS:-192.168.2.1}
}

_nw_log() {
    [ -n "${WIFI_LOG:-}" ] || return 0
    printf '[%s] %s\n' "$(date '+%H:%M:%S' 2>/dev/null || echo '-')" "$*" \
        >>"$WIFI_LOG" 2>/dev/null || true
}

_nw_now() {
    date +%s 2>/dev/null || echo 0
}

_nw_sleep() {
    sleep "${WIFI_POLL_INTERVAL:-1}" 2>/dev/null || sleep 1
}

# ---------------------------------------------------------------------------
# ONLINE marker (R23 P0-2)
# ---------------------------------------------------------------------------
# The boot path gets ONLINE=$NETREC_RUN/netrec.online from netrec-common.sh.
# The GUI ctl sources this library directly (no netrec-common.sh) and runs with
# WIFI_RUN=/tmp/netrec, while init/watchdog watch /run/netrec.online; so the
# default here is the canonical /run/netrec.online and host tests can override
# it with NETREC_ONLINE (or ONLINE).
_nw_online_path() {
    if [ -n "${ONLINE:-}" ]; then
        printf '%s' "$ONLINE"
        return 0
    fi
    if [ -n "${NETREC_ONLINE:-}" ]; then
        printf '%s' "$NETREC_ONLINE"
        return 0
    fi
    printf '%s' /run/netrec.online
}

# Write the ONLINE marker (best effort).  In netrec-net.sh context mark_online
# is also defined: it clears the misc BCB and updates status/log, so delegate
# to it after creating the marker.  Failure to write the marker never fails a
# Wi-Fi connection: the watchdog still accepts wlan0 IP + sshd as online.
_nw_mark_online() {
    _nw_op=$(_nw_online_path)
    _nw_od=${_nw_op%/*}
    [ "$_nw_od" = "$_nw_op" ] || [ -d "$_nw_od" ] || mkdir -p "$_nw_od" 2>/dev/null
    if printf '1\n' >"$_nw_op" 2>/dev/null; then
        _nw_log "online: marked $_nw_op (watchdog disarmed)"
        if type mark_online >/dev/null 2>&1; then
            mark_online >/dev/null 2>&1 || _nw_log "online: mark_online returned $?"
        fi
        return 0
    fi
    _nw_log "online: WARN cannot write $_nw_op (watchdog IP+sshd fallback remains)"
    return 1
}

# ---------------------------------------------------------------------------
# state files
# ---------------------------------------------------------------------------
_nw_state_file() {
    case "$1" in
        scan) printf '%s/wifi.scan.state' "$WIFI_RUN" ;;
        *)    printf '%s/wifi.state' "$WIFI_RUN" ;;
    esac
}

# _nw_state_set scan|connect key=value...
# Written to a temp file and renamed (same dir) so a GUI poll never sees a
# half-written state file.
_nw_state_set() {
    _nw_sf=$(_nw_state_file "$1")
    shift
    _nw_stmp="$_nw_sf.tmp.$$"
    {
        for _nw_kv in "$@"; do
            printf '%s\n' "$_nw_kv"
        done
    } >"$_nw_stmp" 2>/dev/null || {
        rm -f "$_nw_stmp" 2>/dev/null
        return 1
    }
    mv -f "$_nw_stmp" "$_nw_sf" 2>/dev/null || {
        cat "$_nw_stmp" >"$_nw_sf" 2>/dev/null
        rm -f "$_nw_stmp" 2>/dev/null
        return 1
    }
    return 0
}

# _nw_state_get <file> <key>
_nw_state_get() {
    _nw_gf=$1
    _nw_gk=$2
    [ -r "$_nw_gf" ] || return 1
    while IFS= read -r _nw_gl; do
        case "$_nw_gl" in
            "$_nw_gk="*)
                printf '%s' "${_nw_gl#*=}"
                return 0
                ;;
        esac
    done <"$_nw_gf"
    return 1
}

# ---------------------------------------------------------------------------
# interface helpers
# ---------------------------------------------------------------------------
_nw_iface_exists() {
    [ -d "$WIFI_SYSFS_ROOT/class/net/$WIFI_IFACE" ]
}

_nw_iface_up() {
    ip link set "$WIFI_IFACE" up >/dev/null 2>&1 || true
}

_nw_iface_ip() {
    ip -4 addr show dev "$WIFI_IFACE" 2>/dev/null |
        awk '/inet /{sub(/\/.*/, "", $2); print $2; exit}'
}

_nw_iface_gw() {
    ip route show 2>/dev/null |
        awk -v dev="$WIFI_IFACE" '
            /^default/ {
                via = ""; match_dev = 0
                for (i = 1; i <= NF; i++) {
                    if ($i == "via") via = $(i + 1)
                    if ($i == "dev" && $(i + 1) == dev) match_dev = 1
                }
                if (match_dev && via != "") { print via; exit }
            }'
}

# -90 dBm .. -30 dBm -> 0 .. 100 (clamped), rounded to nearest integer
_nw_dbm_to_pct() {
    awk -v d="${1:-0}" 'BEGIN{
        p = int((d + 90) * 100 / 60 + 0.5)
        if (p < 0) p = 0
        if (p > 100) p = 100
        printf "%d", p
    }'
}

# ---------------------------------------------------------------------------
# wpa_cli helpers (always pass -p <ctrl dir> -i <iface>: without -p wpa_cli
# fails with "Failed to connect to non-global ctrl_ifname")
# ---------------------------------------------------------------------------
_nw_wpa() {
    wpa_cli -p "$WPA_CTRL_DIR" -i "$WIFI_IFACE" "$@" 2>/dev/null
}

_nw_wpa_ping() {
    _nw_wpa ping 2>/dev/null | grep -q 'PONG'
}

# status field (ssid=..., wpa_state=..., id=...) from `wpa_cli status`
_nw_wpa_status_field() {
    _nw_wpa status 2>/dev/null |
        awk -F= -v k="$1" '$1 == k { sub(/^[^=]*=/, ""); print; exit }'
}

_nw_iw_link_ssid() {
    iw dev "$WIFI_IFACE" link 2>/dev/null |
        awk '/^[[:space:]]*SSID:/{ sub(/^[[:space:]]*SSID:[[:space:]]?/, ""); print; exit }'
}

_nw_current_ssid() {
    _nw_cs=$(_nw_wpa_status_field ssid)
    if [ -z "$_nw_cs" ]; then
        _nw_cs=$(_nw_iw_link_ssid)
    fi
    printf '%s' "$_nw_cs"
}

_nw_is_connected() {
    _nw_st=$(_nw_wpa_status_field wpa_state)
    if [ -n "$_nw_st" ]; then
        [ "$_nw_st" = "COMPLETED" ]
        return
    fi
    iw dev "$WIFI_IFACE" link 2>/dev/null | grep -q 'Connected to'
}

_nw_current_signal_pct() {
    _nw_dbm=$(_nw_wpa signal_poll 2>/dev/null |
        awk -F= '$1 == "RSSI" { print $2; exit }')
    if [ -z "$_nw_dbm" ] || [ "$_nw_dbm" = "0" ]; then
        _nw_dbm=$(iw dev "$WIFI_IFACE" link 2>/dev/null |
            awk '/signal:/{ print $2 + 0; exit }')
    fi
    if [ -z "$_nw_dbm" ]; then
        printf '0'
        return
    fi
    _nw_dbm_to_pct "$_nw_dbm"
}

# ---------------------------------------------------------------------------
# wpa_supplicant control
# ---------------------------------------------------------------------------
# R30 P1-1: reject CR/LF and every other control character (0x00-0x1f, 0x7f)
# at the config/argument boundary so SSID/PSK can never inject wpa_supplicant
# directives or break the saved profile layout.
_nw_has_ctrl() {
    case "$1" in
        *[[:cntrl:]]*) return 0 ;;
    esac
    _nw_hc=$(printf '%s' "$1" | LC_ALL=C tr -d '\001-\037\177' 2>/dev/null)
    [ "$_nw_hc" != "$1" ]
}

# Quote a value for wpa_supplicant's config/ctrl tokenizer: wrap in double
# quotes and escape backslash + double quote.  SSIDs and passphrases may
# contain spaces (and, rarely, quotes).
_nw_wpa_quote() {
    _nw_q=$(printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')
    printf '"%s"' "$_nw_q"
}

# psk value: 64 hex chars go unquoted (raw key), everything else is a quoted
# passphrase.  wpa_supplicant treats both forms as psk=<value>.
_nw_psk_arg() {
    case "$1" in
        *[!0-9A-Fa-f]*) _nw_wpa_quote "$1"; return ;;
    esac
    if [ "${#1}" -eq 64 ]; then
        printf '%s' "$1"
    else
        _nw_wpa_quote "$1"
    fi
}

# built-in open-SSID config path (device: /etc/netrec/wpa_supplicant.conf;
# host tests may point NETREC_ETC or WIFI_BOOT_CONF at a fixture)
_nw_boot_conf_path() {
    if [ -n "${WIFI_BOOT_CONF:-}" ]; then
        printf '%s' "$WIFI_BOOT_CONF"
        return 0
    fi
    printf '%s' "${NETREC_ETC:-/etc/netrec}/wpa_supplicant.conf"
}

# _nw_write_wpa_conf <path> <ssid> <security> <psk> [profile]
# Write a complete single-network wpa_supplicant config (chmod 600: it may
# contain a PSK).  mode "profile" adds the saved-profile comment header used
# by /cache/nura-wifi.conf; default is the ephemeral connect config.
_nw_write_wpa_conf() {
    _nw_wc_path=$1
    _nw_wc_ssid=$2
    _nw_wc_sec=$3
    _nw_wc_psk=$4
    _nw_wc_kind=${5:-connect}
    case "$_nw_wc_sec" in
        OPEN|WEP|WPA|WPA2|WPA2/WPA3|WPA3) ;;
        *) _nw_log "profile: refusing invalid security token"; return 1 ;;
    esac
    if _nw_has_ctrl "$_nw_wc_ssid" || _nw_has_ctrl "$_nw_wc_psk"; then
        _nw_log "profile: refusing control characters in ssid/psk"
        return 1
    fi
    _nw_wc_dir=${_nw_wc_path%/*}
    [ "$_nw_wc_dir" = "$_nw_wc_path" ] || mkdir -p "$_nw_wc_dir" 2>/dev/null || true
    _nw_wc_tmp="$_nw_wc_path.tmp.$$"
    {
        if [ "$_nw_wc_kind" = "profile" ]; then
            printf '# /cache/nura-wifi.conf — saved by netrec-wifi.sh (Nura recovery R28/R30).\n'
            printf '# Ignore the comment metadata; the file itself is a wpa_supplicant config\n'
            printf '# used by /etc/netrec/netrec-net.sh at the next recovery boot.\n'
            printf '# security=%s\n# ssid_len=%s\n# saved=%s\n' \
                "$_nw_wc_sec" "${#_nw_wc_ssid}" "$(date 2>/dev/null || echo unknown)"
        else
            printf '# generated by netrec-wifi.sh (R27/R30 compatibility); not used by R28 connect.\n'
            printf '# security=%s\n' "$_nw_wc_sec"
        fi
        printf 'ctrl_interface=DIR=%s\n' "$WPA_CTRL_DIR"
        printf 'update_config=0\nap_scan=1\n\nnetwork={\n'
        printf '    ssid=%s\n' "$(_nw_wpa_quote "$_nw_wc_ssid")"
        case "$_nw_wc_sec" in
            OPEN)
                printf '    key_mgmt=NONE\n'
                ;;
            WEP)
                printf '    key_mgmt=NONE\n'
                printf '    wep_key0=%s\n' "$(_nw_wpa_quote "$_nw_wc_psk")"
                printf '    wep_tx_keyidx=0\n'
                ;;
            WPA|WPA2)
                printf '    psk=%s\n' "$(_nw_psk_arg "$_nw_wc_psk")"
                printf '    key_mgmt=WPA-PSK\n'
                ;;
            WPA2/WPA3)
                printf '    psk=%s\n' "$(_nw_psk_arg "$_nw_wc_psk")"
                printf '    key_mgmt=WPA-PSK SAE\n'
                printf '    ieee80211w=1\n'
                ;;
            WPA3)
                printf '    psk=%s\n' "$(_nw_psk_arg "$_nw_wc_psk")"
                printf '    key_mgmt=SAE\n'
                printf '    ieee80211w=2\n'
                ;;
        esac
        printf '    priority=5\n}\n'
    } >"$_nw_wc_tmp" 2>/dev/null || {
        rm -f "$_nw_wc_tmp" 2>/dev/null
        return 1
    }
    chmod 600 "$_nw_wc_tmp" 2>/dev/null || true
    mv -f "$_nw_wc_tmp" "$_nw_wc_path" 2>/dev/null || {
        rm -f "$_nw_wc_tmp" 2>/dev/null
        return 1
    }
    return 0
}

# ---- R28: misc partition / recovery reboot --------------------------------
# Resolve the misc device in the same order as gui-netrec-ctl.sh: DEV_MISC from
# /run/netrec.devs, MISC_PART_DEV, MISC_PART, standard by-name paths, a 4 MiB
# sysfs scan, then NETREC_MISC_FALLBACK.  A 4 KiB BCB write to this device keeps
# the next boot in recovery so the saved profile can be applied at boot time.
_nw_misc_size() { # $1 = device path -> sector count (empty when unknown)
    _nw_ms_real="$1"
    if command -v readlink >/dev/null 2>&1; then
        _nw_ms_r=$(readlink -f "$1" 2>/dev/null) && [ -n "$_nw_ms_r" ] && _nw_ms_real="$_nw_ms_r"
    fi
    _nw_ms_n=${_nw_ms_real##*/}
    [ -r "$NETREC_SYS_BLOCK/$_nw_ms_n/size" ] || return 1
    cat "$NETREC_SYS_BLOCK/$_nw_ms_n/size" 2>/dev/null
}

_nw_misc_ok() { # $1 = candidate path: must be a 4 MiB (8192-sector) block device
    [ -n "$1" ] && [ -e "$1" ] || return 1
    [ -d "$1" ] && return 1
    _nw_mo_sz=$(_nw_misc_size "$1") || _nw_mo_sz=""
    [ -n "$_nw_mo_sz" ] && [ "$_nw_mo_sz" = 8192 ] || return 1
    return 0
}

_nw_misc_dev() {
    _nw_md_devs=${NETREC_DEVS_FILE:-/run/netrec.devs}
    if [ -r "$_nw_md_devs" ]; then
        # Only read DEV_MISC/DEV_CACHE; never source arbitrary code here.
        _nw_md_dm=$(sed -n 's/^DEV_MISC=//p' "$_nw_md_devs" 2>/dev/null | head -n 1 | tr -d ' \r')
        _nw_md_dc=$(sed -n 's/^DEV_CACHE=//p' "$_nw_md_devs" 2>/dev/null | head -n 1 | tr -d ' \r')
    fi
    for _nw_md_cand in "${_nw_md_dm:-}" "${MISC_PART_DEV:-}" "${MISC_PART:-}" \
        /dev/block/by-name/misc /dev/block/bootdevice/by-name/misc \
        /dev/disk/by-partlabel/misc; do
        if _nw_misc_ok "$_nw_md_cand"; then
            printf '%s' "$_nw_md_cand"
            return 0
        fi
    done
    # Prefer a 4 MiB partition on the cache LUN, then any unique 4 MiB one.
    _nw_md_luns="${_nw_md_dc:-} "
    [ -n "${_nw_md_dc:-}" ] || _nw_md_luns=" "
    for _nw_md_lun in $_nw_md_luns; do
        _nw_md_cnt=0; _nw_md_first=""; _nw_md_same=""
        for _nw_md_blk in "$NETREC_SYS_BLOCK"/sd*[0-9]*; do
            [ -r "$_nw_md_blk/size" ] || continue
            [ "$(cat "$_nw_md_blk/size" 2>/dev/null)" = 8192 ] || continue
            _nw_md_name=${_nw_md_blk##*/}
            _nw_md_cand="/dev/$_nw_md_name"
            _nw_misc_ok "$_nw_md_cand" || continue
            _nw_md_cnt=$((_nw_md_cnt + 1))
            _nw_md_first=$_nw_md_cand
            if [ -n "$_nw_md_lun" ]; then
                _nw_md_disk=$(printf '%s' "$_nw_md_name" | sed 's/[0-9][0-9]*$//')
                _nw_md_lunbase=$(printf '%s' "$_nw_md_lun" | sed 's|.*/||; s/[0-9][0-9]*$//')
                [ "$_nw_md_disk" = "$_nw_md_lunbase" ] && _nw_md_same=$_nw_md_cand
            fi
        done
        if [ -n "$_nw_md_same" ]; then
            printf '%s' "$_nw_md_same"
            return 0
        fi
        if [ -z "$_nw_md_lun" ] && [ "$_nw_md_cnt" -eq 1 ]; then
            printf '%s' "$_nw_md_first"
            return 0
        fi
    done
    if _nw_misc_ok "${NETREC_MISC_FALLBACK:-}"; then
        printf '%s' "$NETREC_MISC_FALLBACK"
        return 0
    fi
    return 1
}

# Write the Android bootloader control block command to the first 4 KiB of
# misc (zero-filled first, like gui-netrec-ctl.sh bcb_write).
_nw_write_boot_recovery() {
    _nw_br_cmd=${WIFI_BOOT_CMD:-boot-recovery}
    _nw_br_run=${WIFI_RUN:-${NETREC_RUN:-/run}}
    _nw_br_log=${WIFI_LOG:-/dev/null}
    _nw_br_misc=$(_nw_misc_dev) || {
        _nw_log "misc: no usable misc device (DEV_MISC/MISC_PART_DEV/MISC_PART/scan)"
        return 1
    }
    _nw_br_tmp="$_nw_br_run/netrec-wifi.bcb.$$"
    if ! dd if=/dev/zero of="$_nw_br_tmp" bs=1024 count=4 2>/dev/null; then
        rm -f "$_nw_br_tmp" 2>/dev/null
        return 1
    fi
    if ! printf '%s' "$_nw_br_cmd" |
            dd of="$_nw_br_tmp" bs=1 conv=notrunc 2>/dev/null; then
        rm -f "$_nw_br_tmp" 2>/dev/null
        return 1
    fi
    if ! dd if="$_nw_br_tmp" of="$_nw_br_misc" bs=4096 count=1 conv=notrunc 2>>"$_nw_br_log"; then
        rm -f "$_nw_br_tmp" 2>/dev/null
        return 1
    fi
    sync 2>/dev/null || true
    rm -f "$_nw_br_tmp" 2>/dev/null
    _nw_log "misc: wrote '$_nw_br_cmd' to $_nw_br_misc (next boot stays in recovery)"
    return 0
}

# Reboot from recovery into recovery again so the saved profile is applied by
# the normal boot path.  The fake command in host tests just records the call.
_nw_reboot_recovery() {
    _nw_br_rlog=${WIFI_LOG:-/dev/null}
    _nw_br_bin=${WIFI_REBOOT_BIN:-reboot}
    if [ -n "${WIFI_REBOOT_SCRIPT:-}" ]; then
        # Host test hook: run a NON-executable fake script via sh (no chmod).
        sh "$WIFI_REBOOT_SCRIPT" -f >>"$_nw_br_rlog" 2>&1
        _nw_brc=$?
    elif command -v "$_nw_br_bin" >/dev/null 2>&1; then
        "$_nw_br_bin" -f >>"$_nw_br_rlog" 2>&1
        _nw_brc=$?
    elif command -v busybox >/dev/null 2>&1; then
        busybox reboot -f >>"$_nw_br_rlog" 2>&1
        _nw_brc=$?
    else
        _nw_brc=1
    fi
    _nw_log "reboot -f returned rc=$_nw_brc (on device it does not return)"
    [ "$_nw_brc" -eq 0 ] && return 0
    return 1
}

# Read the SSID of a saved profile (R28 boot path uses it for static IPs).
_nw_profile_ssid() {
    [ -r "$1" ] || return 1
    awk '
        /^[[:space:]]*ssid=/ {
            v = $0
            sub(/^[[:space:]]*ssid=[[:space:]]*/, "", v)
            sub(/[[:space:]]*$/, "", v)
            if (v ~ /^".*"$/) v = substr(v, 2, length(v) - 2)
            gsub(/\\"/, "\"", v)
            gsub(/\\\\/, "\\", v)
            print v
            exit
        }' "$1" 2>/dev/null
}

_nw_ssid_is_static() { # $1 = SSID; list is space/| separated; a multi-word SSID
    # may also be given as the whole value or separated with '|'
    [ -n "$1" ] || return 1
    [ "${NETREC_STATIC_SSIDS:-}" = "$1" ] && return 0
    case "|${NETREC_STATIC_SSIDS:-}|" in
        *"|$1|"*) return 0 ;;
    esac
    for _nw_sis in ${NETREC_STATIC_SSIDS:-}; do
        [ "$_nw_sis" = "$1" ] && return 0
    done
    return 1
}

# ---------------------------------------------------------------------------
# scanning
# ---------------------------------------------------------------------------
# true when a wpa_cli scan_results dump has at least one BSS row
_nw_scan_results_have_rows() {
    [ -s "$1" ] || return 1
    awk 'NR > 1 && $0 ~ /^[0-9a-fA-F][0-9a-fA-F]:/ { found = 1; exit }
         END { exit !found }' "$1"
}

# Parse a wpa_cli scan_results dump:
#   bssid<TAB>freq<TAB>signal<TAB>flags<TAB>ssid
# dedupe by SSID (strongest wins), drop hidden/empty SSIDs, sort strongest
# first, map flags -> OPEN|WEP|WPA|WPA2|WPA2/WPA3|WPA3 and dBm -> percent.
_nw_scan_parse_wpa() { # $1 dump file  $2 current ssid  $3 output file
    awk -v conn="$2" '
        function pct(d) {
            p = int((d + 90) * 100 / 60 + 0.5)
            if (p < 0) p = 0
            if (p > 100) p = 100
            return p
        }
        function sec(flags) {
            if (flags ~ /WPA3/ || flags ~ /SAE/) {
                if (flags ~ /WPA2/ || flags ~ /RSN/) return "WPA2/WPA3"
                return "WPA3"
            }
            if (flags ~ /WPA2/ || flags ~ /RSN/) return "WPA2"
            if (flags ~ /WPA-/) return "WPA"
            if (flags ~ /WEP/) return "WEP"
            return "OPEN"
        }
        BEGIN { FS = "\t"; n = 0 }
        {
            if (NF < 4) next
            if ($1 !~ /^[0-9a-fA-F][0-9a-fA-F]:/) next
            freq = $2 + 0
            sig = $3 + 0
            flags = $4
            ssid = (NF >= 5) ? $5 : ""
            if (ssid == "") next
            if (ssid ~ /^\\x00/) next
            s = sec(flags)
            if (ssid in index_of) {
                i = index_of[ssid]
                if (sig > sigv[i]) {
                    sigv[i] = sig; freqv[i] = freq; secv[i] = s
                }
            } else {
                n++
                index_of[ssid] = n
                ssidv[n] = ssid; sigv[n] = sig; freqv[n] = freq; secv[n] = s
            }
        }
        END {
            for (a = 1; a <= n; a++) {
                m = a
                for (b = a + 1; b <= n; b++) {
                    if (sigv[b] > sigv[m] ||
                        (sigv[b] == sigv[m] && ssidv[b] < ssidv[m])) m = b
                }
                t = ssidv[a]; ssidv[a] = ssidv[m]; ssidv[m] = t
                t = sigv[a];  sigv[a]  = sigv[m];  sigv[m]  = t
                t = freqv[a]; freqv[a] = freqv[m]; freqv[m] = t
                t = secv[a];  secv[a]  = secv[m];  secv[m]  = t
            }
            for (a = 1; a <= n; a++) {
                c = (ssidv[a] == conn) ? 1 : 0
                printf "wifi|%s|%d|%d|%s|%d|%d\n",
                    ssidv[a], sigv[a], pct(sigv[a]), secv[a], freqv[a], c
            }
        }' "$1" >"$3"
}

# Parse `iw dev <if> scan` BSS blocks (fallback when wpa_cli is unusable):
#   BSS <bssid>(on <if>) [-- associated]
#         freq: 2412
#         signal: -45.00 dBm
#         SSID: Home Net
#         RSN:/WPA: ... capability: ESS Privacy
_nw_scan_parse_iw() { # $1 iw dump file  $2 current ssid  $3 output file
    awk -v conn="$2" '
        function pct(d) {
            p = int((d + 90) * 100 / 60 + 0.5)
            if (p < 0) p = 0
            if (p > 100) p = 100
            return p
        }
        function flush(   s, i) {
            if (ssid == "") { reset(); return }
            if (ssid ~ /^\\x00/) { reset(); return }
            if (rsn) {
                if (sae) s = (psk ? "WPA2/WPA3" : "WPA3")
                else s = "WPA2"
            } else if (wpa) {
                s = "WPA"
            } else if (priv) {
                s = "WEP"
            } else {
                s = "OPEN"
            }
            if (ssid in index_of) {
                i = index_of[ssid]
                if (sig > sigv[i]) {
                    sigv[i] = sig; freqv[i] = freq; secv[i] = s
                }
            } else {
                n++
                index_of[ssid] = n
                ssidv[n] = ssid; sigv[n] = sig; freqv[n] = freq; secv[n] = s
            }
            reset()
        }
        function reset() {
            ssid = ""; sig = -100; freq = 0
            rsn = 0; wpa = 0; priv = 0; sae = 0; psk = 0
        }
        BEGIN { n = 0; reset() }
        /^BSS / { flush(); next }
        /^[[:space:]]*freq:/ { freq = $2 + 0 }
        /^[[:space:]]*signal:/ { sig = $2 + 0 }
        /^[[:space:]]*SSID:/ {
            line = $0
            sub(/^[[:space:]]*SSID:[[:space:]]?/, "", line)
            ssid = line
        }
        /^[[:space:]]*RSN:/ { rsn = 1 }
        /^[[:space:]]*WPA:/ { wpa = 1 }
        /^[[:space:]]*capability:/ { if ($0 ~ /Privacy/) priv = 1 }
        /^[[:space:]]*\*[[:space:]]*Authentication suites:/ {
            if ($0 ~ /SAE/) sae = 1
            if ($0 ~ /PSK/) psk = 1
        }
        END {
            flush()
            for (a = 1; a <= n; a++) {
                m = a
                for (b = a + 1; b <= n; b++) {
                    if (sigv[b] > sigv[m] ||
                        (sigv[b] == sigv[m] && ssidv[b] < ssidv[m])) m = b
                }
                t = ssidv[a]; ssidv[a] = ssidv[m]; ssidv[m] = t
                t = sigv[a];  sigv[a]  = sigv[m];  sigv[m]  = t
                t = freqv[a]; freqv[a] = freqv[m]; freqv[m] = t
                t = secv[a];  secv[a]  = secv[m];  secv[m]  = t
            }
            for (a = 1; a <= n; a++) {
                c = (ssidv[a] == conn) ? 1 : 0
                printf "wifi|%s|%d|%d|%s|%d|%d\n",
                    ssidv[a], sigv[a], pct(sigv[a]), secv[a], freqv[a], c
            }
        }' "$1" >"$3"
}

# Run a command with a hard timeout; stdout -> $2, stderr -> $2.err.
# Returns the command status, or 124 when the timeout fired.
_nw_run_timeout() { # $1 timeout s  $2 out file  cmd...
    _nw_to=$1
    _nw_out=$2
    shift 2
    ( "$@" >"$_nw_out" 2>"$_nw_out.err" ) &
    _nw_pid=$!
    _nw_el=0
    while kill -0 "$_nw_pid" 2>/dev/null; do
        if [ "$_nw_el" -ge "$_nw_to" ]; then
            kill "$_nw_pid" 2>/dev/null
            _nw_w=0
            while kill -0 "$_nw_pid" 2>/dev/null && [ "$_nw_w" -lt 2 ]; do
                sleep 1 2>/dev/null || true
                _nw_w=$((_nw_w + 1))
            done
            kill -9 "$_nw_pid" 2>/dev/null
            wait "$_nw_pid" 2>/dev/null
            return 124
        fi
        sleep 1 2>/dev/null || true
        _nw_el=$((_nw_el + 1))
    done
    wait "$_nw_pid"
    return $?
}

_nw_scan_fail() { # $1 error token
    _nw_state_set scan "state=failed" "count=0" "error=$1"
    _nw_log "scan: failed ($1)"
    printf 'wifi-scan|fail|error=%s\n' "$1"
}

# wifi_scan: public entry point (also called by netrec-ctl.sh wifi-scan)
wifi_scan() {
    _nw_init
    _nw_sst="$WIFI_RUN/wifi.scan.state"
    _nw_srf="$WIFI_RUN/wifi.scan.results"
    _nw_sraw="$WIFI_RUN/wifi.scan.raw"
    _nw_siw="$WIFI_RUN/wifi.scan.iw"
    : >"$_nw_srf" 2>/dev/null || true
    _nw_state_set scan "state=scanning" "count=0" "error="
    _nw_log "scan: start iface=$WIFI_IFACE"

    if ! _nw_iface_exists; then
        _nw_scan_fail no-wlan0
        return 1
    fi
    _nw_iface_up

    _nw_sconn=$(_nw_current_ssid)
    _nw_sdeadline=$(( $(_nw_now) + WIFI_SCAN_BUDGET ))
    _nw_sgot=0

    # --- primary path: wpa_cli scan + scan_results (supplicant already runs) --
    if _nw_wpa_ping; then
        _nw_wpa scan >/dev/null 2>&1 || true
        _nw_sw=0
        _nw_last=-1
        _nw_stable=0
        # `wpa_cli scan_results` right after `scan` returns the *cached* list
        # (often just the currently associated AP), so wait until the row count
        # stops changing for a couple of polls (>=2s), bounded by the budget.
        while [ "$_nw_sw" -lt "$WIFI_SCAN_BUDGET" ]; do
            _nw_sleep
            _nw_sw=$((_nw_sw + 1))
            if _nw_wpa scan_results >"$_nw_sraw" 2>/dev/null &&
                _nw_scan_results_have_rows "$_nw_sraw"; then
                _nw_cnt=$(grep -c '[^[:space:]]' "$_nw_sraw" 2>/dev/null || echo 0)
                if [ "$_nw_cnt" = "$_nw_last" ]; then
                    _nw_stable=$((_nw_stable + 1))
                else
                    _nw_last=$_nw_cnt
                    _nw_stable=0
                fi
                if [ "$_nw_sw" -ge 3 ] && [ "$_nw_stable" -ge 1 ]; then
                    _nw_sgot=1
                    break
                fi
            fi
        done
        if [ "$_nw_sgot" = 1 ]; then
            if _nw_scan_parse_wpa "$_nw_sraw" "$_nw_sconn" "$_nw_srf"; then
                _nw_log "scan: parsed $(wc -l <"$_nw_srf" | tr -d ' ') AP(s) via wpa_cli scan_results"
            else
                _nw_sgot=0
            fi
        fi
    fi

    # --- fallback: parse `iw dev <if> scan` -----------------------------------
    if [ "$_nw_sgot" != 1 ]; then
        if ! command -v iw >/dev/null 2>&1; then
            _nw_scan_fail scan-tool-missing
            return 1
        fi
        _nw_sremain=$(( _nw_sdeadline - $(_nw_now) ))
        [ "$_nw_sremain" -lt 3 ] && _nw_sremain=3
        [ "$_nw_sremain" -gt "$WIFI_IW_SCAN_TIMEOUT" ] &&
            _nw_sremain=$WIFI_IW_SCAN_TIMEOUT
        _nw_log "scan: fallback iw scan (timeout ${_nw_sremain}s)"
        _nw_run_timeout "$_nw_sremain" "$_nw_siw" \
            iw dev "$WIFI_IFACE" scan
        _nw_src=$?
        if [ "$_nw_src" = 124 ]; then
            _nw_scan_fail scan-timeout
            return 1
        elif [ "$_nw_src" != 0 ]; then
            _nw_log "scan: iw scan rc=$_nw_src: $(head -n 3 "$_nw_siw.err" 2>/dev/null | tr '\n' ' ')"
            _nw_scan_fail scan-failed
            return 1
        fi
        if ! _nw_scan_parse_iw "$_nw_siw" "$_nw_sconn" "$_nw_srf"; then
            _nw_scan_fail parse-failed
            return 1
        fi
    fi

    _nw_scount=$(wc -l <"$_nw_srf" 2>/dev/null | tr -d ' ')
    _nw_scount=${_nw_scount:-0}
    _nw_state_set scan "state=done" "count=$_nw_scount" "error="
    _nw_log "scan: done count=$_nw_scount"
    cat "$_nw_srf" 2>/dev/null
    printf 'wifi-scan|done|count=%s\n' "$_nw_scount"
    return 0
}

# ---------------------------------------------------------------------------
# connection / addressing helpers (no background worker in R28)
# ---------------------------------------------------------------------------
# udhcpc event script generated at connect time.  The default busybox script
# (/usr/share/udhcpc/default.script) is not part of the initramfs, so a very
# small one is written here: configure address, default route and resolv.conf.
_nw_write_udhcpc_script() { # $1 output path
    _nw_us=$1
    cat >"$_nw_us" <<EOF
#!/bin/sh
# generated by netrec-wifi.sh — minimal udhcpc event script
RESOLV='$WIFI_RESOLV_CONF'
case "\$1" in
    deconfig)
        ip addr flush dev "\$interface" 2>/dev/null
        ;;
    bound|renew)
        ip addr flush dev "\$interface" 2>/dev/null
        ip link set "\$interface" up 2>/dev/null
        [ -n "\$ip" ] && ip addr add "\$ip/\$mask" dev "\$interface" 2>/dev/null
        [ -n "\$router" ] && ip route del default dev "\$interface" 2>/dev/null
        [ -n "\$router" ] && ip route add default via "\$router" dev "\$interface" 2>/dev/null
        if [ -n "\$dns" ]; then
            : >"\$RESOLV" 2>/dev/null
            for _d in \$dns; do
                printf 'nameserver %s\n' "\$_d" >>"\$RESOLV" 2>/dev/null
            done
        fi
        ;;
esac
exit 0
EOF
    chmod 0755 "$_nw_us" 2>/dev/null || return 1
    return 0
}

_nw_ip_flush() {
    ip addr flush dev "$WIFI_IFACE" >/dev/null 2>&1 || true
    ip route del default dev "$WIFI_IFACE" >/dev/null 2>&1 || true
}

# True when the interface has a usable (non link-local) IPv4 address.
wifi_has_ip() {
    _nw_init
    _nw_hip=$(_nw_iface_ip)
    case "$_nw_hip" in
        ''|169.254.*) return 1 ;;
    esac
    return 0
}

# DHCP: flush and run udhcpc one-shot; success only when a lease is applied.
wifi_apply_dhcp() {
    _nw_init
    command -v udhcpc >/dev/null 2>&1 || return 1
    _nw_udscript="$WIFI_RUN/udhcpc.script"
    _nw_write_udhcpc_script "$_nw_udscript" || return 1
    _nw_iface_up
    _nw_ip_flush
    _nw_log "dhcp: udhcpc -i $WIFI_IFACE -n -q -t $WIFI_DHCP_TRIES -T $WIFI_DHCP_PAUSE"
    udhcpc -i "$WIFI_IFACE" -n -q -f -t "$WIFI_DHCP_TRIES" \
        -T "$WIFI_DHCP_PAUSE" -s "$_nw_udscript" >>"$WIFI_LOG" 2>&1
    _nw_udrc=$?
    _nw_log "dhcp: udhcpc rc=$_nw_udrc"
    [ "$_nw_udrc" -eq 0 ] || return 1
    wifi_has_ip
}

# Static fallback (also used by netrec-net.sh for a saved profile).
wifi_apply_static() {
    _nw_init
    _nw_ip_flush
    ip addr add "$NETREC_IP/$NETREC_PREFIX" dev "$WIFI_IFACE" \
        >>"$WIFI_LOG" 2>&1 || return 1
    ip link set "$WIFI_IFACE" up >/dev/null 2>&1 || true
    if ! ip route add default via "$NETREC_GW" dev "$WIFI_IFACE" \
            >>"$WIFI_LOG" 2>&1; then
        ip route replace default via "$NETREC_GW" dev "$WIFI_IFACE" \
            >>"$WIFI_LOG" 2>&1 || return 1
    fi
    if [ -n "$WIFI_RESOLV_CONF" ]; then
        printf 'nameserver %s\n' "$NETREC_DNS" >"$WIFI_RESOLV_CONF" 2>/dev/null || true
    fi
    _nw_log "static: $NETREC_IP/$NETREC_PREFIX gw $NETREC_GW"
    wifi_has_ip
}

# Save a working profile for the next recovery boot (netrec-net.sh prefers it
# over /etc/netrec/wpa_supplicant.conf).  It is a valid wpa_supplicant config:
# /cache is a plain ext4 partition of the recovery device, and the PSK is only
# used by this recovery session; the profile is chmod 600 and documented.
wifi_save_profile() { # $1 ssid  $2 security  $3 psk (may be empty)
    _nw_init
    [ "${WIFI_SAVE_CONFIG:-1}" = "1" ] || return 0
    _nw_write_wpa_conf "$WIFI_CACHE_CONF" "$1" "$2" "$3" profile || return 1
    _nw_log "profile: saved $WIFI_CACHE_CONF (ssid=$1 security=$2)"
    return 0
}

# Public connect entry point (R28).  No scan, no worker, no supplicant restart:
# same SSID -> immediate ok; different SSID -> save profile + misc + reboot.
wifi_connect() { # $1 ssid  $2 security  $3 psk
    _nw_init
    _nw_kssid=${1:-}
    _nw_ksec=$(printf '%s' "${2:-OPEN}" | tr 'a-z' 'A-Z')
    _nw_kpsk=${3:-}
    case "$_nw_ksec" in
        OPEN|WEP|WPA|WPA2|WPA2/WPA3|WPA3) ;;
        *) _nw_ksec="" ;;
    esac
    if [ -z "$_nw_kssid" ]; then
        _nw_state_set connect "state=failed" "ssid=" "error=ssid-required" "ip="
        printf 'wifi-connect|fail|error=ssid-required\n'
        return 1
    fi
    if _nw_has_ctrl "$_nw_kssid"; then
        _nw_state_set connect "state=failed" "ssid=" "error=bad-ssid" "ip="
        printf 'wifi-connect|fail|error=bad-ssid\n'
        return 1
    fi
    if _nw_has_ctrl "$_nw_kpsk"; then
        _nw_state_set connect "state=failed" "ssid=$_nw_kssid" "error=bad-psk" "ip="
        printf 'wifi-connect|fail|error=bad-psk\n'
        return 1
    fi
    if [ -z "$_nw_ksec" ]; then
        _nw_state_set connect "state=failed" "ssid=$_nw_kssid" "error=bad-security" "ip="
        printf 'wifi-connect|fail|error=bad-security\n'
        return 1
    fi
    if ! _nw_iface_exists; then
        _nw_state_set connect "state=failed" "ssid=$_nw_kssid" "error=no-wlan0" "ip="
        printf 'wifi-connect|fail|error=no-wlan0\n'
        return 1
    fi
    if [ "$_nw_ksec" != "OPEN" ] && [ -z "$_nw_kpsk" ]; then
        _nw_state_set connect "state=failed" "ssid=$_nw_kssid" "error=psk-required" "ip="
        printf 'wifi-connect|fail|error=psk-required\n'
        return 1
    fi

    # --- same SSID already associated: absolutely no supplicant/scan/reboot ---
    _nw_kcur=$(_nw_current_ssid)
    if [ "$_nw_kcur" = "$_nw_kssid" ] && _nw_is_connected; then
        _nw_kip=$(_nw_iface_ip)
        _nw_ksrc=dhcp
        if _nw_ssid_is_static "$_nw_kssid"; then
            # R28: home SSIDs always get the static address; re-applying it is
            # addressing-only and never touches the supplicant / firmware.
            if wifi_apply_static; then
                _nw_ksrc=static
            fi
        else
            _nw_kbadip=0
            case "$_nw_kip" in ''|169.254.*) _nw_kbadip=1 ;; esac
            if [ "$_nw_kbadip" = "1" ]; then
                if wifi_apply_dhcp; then
                    _nw_ksrc=dhcp
                elif wifi_apply_static; then
                    _nw_ksrc=static
                fi
            fi
        fi
        _nw_kip=$(_nw_iface_ip)
        _nw_mark_online || true
        _nw_state_set connect "state=connected" "ssid=$_nw_kssid" "error=" \
            "ip=$_nw_kip" "ip_source=$_nw_ksrc" "security=$_nw_ksec"
        _nw_log "connect: same SSID $_nw_kssid already associated (no scan/restart/reboot) ip=$_nw_kip"
        printf 'wifi-connect|ok|ssid=%s|ip=%s\n' "$_nw_kssid" "$_nw_kip"
        return 0
    fi

    # --- different SSID: persist a boot-time profile and reboot recovery ----
    _nw_log "connect: different SSID (current='${_nw_kcur:-none}', target=$_nw_kssid) -> save profile + reboot"
    # R30 P2-3: stage the profile first; only commit it after the misc BCB
    # write succeeded so a misc failure leaves the previous profile untouched.
    _nw_kstaged=""
    if [ "${WIFI_SAVE_CONFIG:-1}" = "1" ]; then
        _nw_kstaged="$WIFI_CACHE_CONF.staged.$$"
        if ! _nw_write_wpa_conf "$_nw_kstaged" "$_nw_kssid" "$_nw_ksec" "$_nw_kpsk" profile; then
            rm -f "$_nw_kstaged" 2>/dev/null
            _nw_state_set connect "state=failed" "ssid=$_nw_kssid" \
                "error=profile-write-failed" "ip=" "security=$_nw_ksec"
            printf 'wifi-connect|fail|error=profile-write-failed\n'
            return 1
        fi
    fi
    if ! _nw_write_boot_recovery; then
        [ -n "$_nw_kstaged" ] && rm -f "$_nw_kstaged" 2>/dev/null
        _nw_state_set connect "state=failed" "ssid=$_nw_kssid" \
            "error=misc-write-failed" "ip=" "security=$_nw_ksec"
        printf 'wifi-connect|fail|error=misc-write-failed\n'
        return 1
    fi
    if [ -n "$_nw_kstaged" ]; then
        if ! mv -f "$_nw_kstaged" "$WIFI_CACHE_CONF" 2>/dev/null; then
            rm -f "$_nw_kstaged" 2>/dev/null
            _nw_state_set connect "state=failed" "ssid=$_nw_kssid" \
                "error=profile-write-failed" "ip=" "security=$_nw_ksec"
            printf 'wifi-connect|fail|error=profile-write-failed\n'
            return 1
        fi
        _nw_log "profile: saved $WIFI_CACHE_CONF (ssid=$_nw_kssid security=$_nw_ksec)"
    fi
    _nw_state_set connect "state=connecting" "ssid=$_nw_kssid" "error=" \
        "ip=" "security=$_nw_ksec" "message=正在重启恢复环境以连接…"
    if ! _nw_reboot_recovery; then
        _nw_state_set connect "state=failed" "ssid=$_nw_kssid" \
            "error=reboot-failed" "ip=" "security=$_nw_ksec"
        printf 'wifi-connect|fail|error=reboot-failed\n'
        return 1
    fi
    printf 'wifi-connect|ok|reboot=1\n'
    return 0
}

# ---------------------------------------------------------------------------
# disconnect / status / saved profile lookup
# ---------------------------------------------------------------------------
wifi_disconnect() {
    _nw_init
    # R28: dropping the saved profile and returning to the built-in default
    # config requires a recovery reboot; no dynamic wpa_cli/IP work here.
    # R30 P2-5: write/validate the misc BCB first; only remove the profile and
    # flush IPv4 after that succeeded, so a misc failure keeps everything as-is.
    _nw_log "disconnect: writing boot-recovery + reboot"
    if ! _nw_write_boot_recovery; then
        _nw_state_set connect "state=failed" "ssid=" "error=misc-write-failed" "ip="
        printf 'wifi-disconnect|fail|error=misc-write-failed\n'
        return 1
    fi
    rm -f "$WIFI_CACHE_CONF" "$WIFI_CACHE_CONF.bad" 2>/dev/null || true
    # drop the old IPv4 so nothing can mistake the stale lease for online
    _nw_ip_flush || true
    _nw_state_set connect "state=disconnected" "ssid=" "error=" "ip=" \
        "message=正在重启恢复环境以使用默认配置…"
    if ! _nw_reboot_recovery; then
        _nw_state_set connect "state=failed" "ssid=" "error=reboot-failed" "ip="
        printf 'wifi-disconnect|fail|error=reboot-failed\n'
        return 1
    fi
    _nw_state_set connect "state=disconnected" "ssid=" "error=" "ip="
    printf 'wifi-disconnect|ok|reboot=1\n'
    return 0
}

wifi_status() {
    _nw_init
    _nw_ind=0
    _nw_iss=""
    _nw_iip=""
    _nw_igw=""
    _nw_isig=0
    if _nw_iface_exists; then
        _nw_iip=$(_nw_iface_ip)
        _nw_igw=$(_nw_iface_gw)
        _nw_iss=$(_nw_current_ssid)
        if _nw_is_connected; then
            _nw_ind=1
            _nw_isig=$(_nw_current_signal_pct)
        fi
    fi
    printf 'wifi-status|connected=%s|ssid=%s|ip=%s|gw=%s|signal=%s\n' \
        "$_nw_ind" "$_nw_iss" "$_nw_iip" "$_nw_igw" "$_nw_isig"
    return 0
}

# echo the saved profile path when it exists and looks like a wpa_supplicant
# config; netrec-net.sh uses this at boot to prefer the GUI-connected AP.
wifi_saved_conf_path() {
    _nw_init
    [ -r "$WIFI_CACHE_CONF" ] || return 1
    grep -q '^[[:space:]]*network=' "$WIFI_CACHE_CONF" 2>/dev/null || return 1
    printf '%s' "$WIFI_CACHE_CONF"
}
