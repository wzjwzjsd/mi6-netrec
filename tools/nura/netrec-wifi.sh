#!/bin/sh
# netrec-wifi.sh — Nura netrec recovery Wi-Fi scan/connect/disconnect/status
# backend (R17).  Sourced by:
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
#                                 spawn the background worker, wait for the
#                                 result, print "wifi-connect|ok|...|fail|..."
#                                 On success (and when a failed attempt restores
#                                 the previous network with an IP) the ONLINE
#                                 marker is written so netrec-watchdog disarms
#                                 (R23 P0-2).  A failed attempt reports state=
#                                 failed immediately, then restores in the
#                                 background worker.
#   wifi_disconnect               disconnect + drop IP, print "wifi-disconnect|ok"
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
#     wifi-connect|ok|ssid=<...>|ip=<...>
#     wifi-connect|fail|error=<token>
#   wifi-disconnect:
#     wifi-disconnect|ok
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
#   WIFI_ASSOC_TIMEOUT=20          seconds to wait for wpa_state=COMPLETED
#   WIFI_POLL_INTERVAL=1           seconds between status polls
#   WIFI_CONNECT_DEADLINE=55       seconds the ctl caller waits for the worker
#   WIFI_RESTORE_PREV_TIMEOUT=12   seconds restore waits for the previous net
#   WIFI_RESTORE_BOOT_TIMEOUT=15   seconds restore waits after supplicant restart
#   WIFI_BOOT_CONF=<dir>/wpa_supplicant.conf  built-in open-SSID config used by
#                                  restore (default ${NETREC_ETC:-/etc/netrec}/...)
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
# Connection uses wpa_cli add_network/set_network/select_network; a successful
# connect saves the profile for the next recovery boot (netrec-net.sh prefers
# it over /etc/netrec/wpa_supplicant.conf).
# R23 P0-2: a successful connect writes the ONLINE marker (see _nw_mark_online)
# even when this file is used by the touch GUI (gui-netrec-ctl.sh), which does
# not source netrec-common.sh.  netrec-watchdog.sh additionally accepts
# "usable IPv4 + sshd listening" as an online signal.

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
    WIFI_CONNECT_DEADLINE=${WIFI_CONNECT_DEADLINE:-55}
    WIFI_RESTORE_PREV_TIMEOUT=${WIFI_RESTORE_PREV_TIMEOUT:-12}
    WIFI_RESTORE_BOOT_TIMEOUT=${WIFI_RESTORE_BOOT_TIMEOUT:-15}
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
    iw dev "$WIFI_IFACE" link 2>/dev/null | grep -q '^Connected'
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

# supplicant config: saved profile first, then the built-in open-SSID config
_nw_wpa_conf_path() {
    if [ -r "$WIFI_CACHE_CONF" ] && grep -q '^[[:space:]]*network=' "$WIFI_CACHE_CONF" 2>/dev/null; then
        printf '%s' "$WIFI_CACHE_CONF"
        return 0
    fi
    _nw_bc=$(_nw_boot_conf_path)
    if [ -r "$_nw_bc" ]; then
        printf '%s' "$_nw_bc"
        return 0
    fi
    return 1
}

_nw_ensure_supplicant() {
    _nw_wpa_ping && return 0
    command -v "$WPA_SUPPLICANT_BIN" >/dev/null 2>&1 || return 1
    _nw_conf=$(_nw_wpa_conf_path) || _nw_conf=""
    if [ -z "$_nw_conf" ]; then
        _nw_conf="$WIFI_RUN/wpa_supplicant.generated.conf"
        {
            printf 'ctrl_interface=DIR=%s\n' "$WPA_CTRL_DIR"
            printf 'update_config=0\nap_scan=1\n'
        } >"$_nw_conf" 2>/dev/null || return 1
    fi
    _nw_iface_up
    "$WPA_SUPPLICANT_BIN" -B -Dnl80211 -i "$WIFI_IFACE" \
        -c "$_nw_conf" -P "$WIFI_RUN/wpa_supplicant.pid" \
        >>"$WIFI_LOG" 2>&1 || true
    _nw_i=0
    while [ "$_nw_i" -lt 5 ]; do
        _nw_wpa_ping && return 0
        sleep 1 2>/dev/null || true
        _nw_i=$((_nw_i + 1))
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
# connection worker (background; writes wifi.state, never prints to stdout)
# ---------------------------------------------------------------------------
_nw_worker_fail() { # $1 ssid  $2 error
    _nw_state_set connect "state=failed" "ssid=$1" "error=$2" "ip="
    _nw_log "connect: FAILED ssid=$1 error=$2"
    return 1
}

# Apply one set_network key value; returns non-zero when wpa_cli says FAIL.
_nw_wpa_set() { # $1 network id  $2 key  $3 value
    _nw_setout=$(_nw_wpa set_network "$1" "$2" "$3" 2>/dev/null)
    case "$_nw_setout" in
        FAIL*) return 1 ;;
    esac
    return 0
}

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
    _nw_spdir=${WIFI_CACHE_CONF%/*}
    [ "$_nw_spdir" = "$WIFI_CACHE_CONF" ] && _nw_spdir=.
    mkdir -p "$_nw_spdir" 2>/dev/null || return 1
    _nw_sptmp="$WIFI_CACHE_CONF.tmp.$$"
    {
        printf '# /cache/nura-wifi.conf — saved by netrec-wifi.sh (Nura recovery R17).\n'
        printf '# Ignore the comment metadata; the file itself is a wpa_supplicant config\n'
        printf '# used by /etc/netrec/netrec-net.sh at the next recovery boot.\n'
        printf '# ssid=%s\n# security=%s\n# saved=%s\n' \
            "$1" "$2" "$(date 2>/dev/null || echo unknown)"
        printf 'ctrl_interface=DIR=%s\n' "$WPA_CTRL_DIR"
        printf 'update_config=0\nap_scan=1\n\nnetwork={\n'
        printf '    ssid=%s\n' "$(_nw_wpa_quote "$1")"
        case "$2" in
            OPEN)
                printf '    key_mgmt=NONE\n'
                ;;
            WEP)
                printf '    key_mgmt=NONE\n'
                printf '    wep_key0=%s\n' "$(_nw_wpa_quote "$3")"
                printf '    wep_tx_keyidx=0\n'
                ;;
            *)
                printf '    psk=%s\n' "$(_nw_psk_arg "$3")"
                printf '    key_mgmt=WPA-PSK\n'
                ;;
        esac
        printf '    priority=5\n}\n'
    } >"$_nw_sptmp" 2>/dev/null || return 1
    chmod 600 "$_nw_sptmp" 2>/dev/null || true
    mv -f "$_nw_sptmp" "$WIFI_CACHE_CONF" 2>/dev/null || return 1
    _nw_log "profile: saved $WIFI_CACHE_CONF (ssid=$1 security=$2)"
    return 0
}

# Restore connectivity after a failed connect attempt.
# Stage 1: select the previously active network again (we never remove it; the
# supplicant's select_network only *disables* the other networks).
# Stage 2: if that fails, restart wpa_supplicant with the boot config and apply
# the static address so 192.168.2.240 always comes back.
# R23 P0-2: when the restore regains association + an IP, the ONLINE marker is
# written again (the boot may have been online before the failed GUI attempt).
# Returns 0 only when wpa_state=COMPLETED AND a usable IPv4 address is up.
wifi_restore_default() {
    _nw_rprev=${1:-}
    _nw_log "restore: previous network id='${_nw_rprev:-none}'"
    if [ -n "$_nw_rprev" ]; then
        _nw_wpa enable_network "$_nw_rprev" >/dev/null 2>&1 || true
        _nw_wpa select_network "$_nw_rprev" >/dev/null 2>&1 || true
        _nw_wpa reassociate >/dev/null 2>&1 || true
        _nw_rw=0
        while [ "$_nw_rw" -lt "${WIFI_RESTORE_PREV_TIMEOUT:-12}" ]; do
            [ "$(_nw_wpa_status_field wpa_state 2>/dev/null)" = "COMPLETED" ] && break
            sleep 1
            _nw_rw=$((_nw_rw + 1))
        done
    fi
    if [ "$(_nw_wpa_status_field wpa_state 2>/dev/null)" != "COMPLETED" ]; then
        _nw_log "restore: previous network not usable, restarting supplicant with boot config"
        killall wpa_supplicant >/dev/null 2>&1 || pkill -x wpa_supplicant >/dev/null 2>&1 || true
        sleep 1
        ip link set "$WIFI_IFACE" up 2>/dev/null || true
        _nw_rconf=$(_nw_boot_conf_path) || _nw_rconf=""
        if [ -n "$_nw_rconf" ] && [ -r "$_nw_rconf" ] &&
                command -v "${WPA_SUPPLICANT_BIN:-wpa_supplicant}" >/dev/null 2>&1; then
            "${WPA_SUPPLICANT_BIN:-wpa_supplicant}" -B -Dnl80211 -i "$WIFI_IFACE" \
                -c "$_nw_rconf" -P "$WIFI_RUN/wpa_supplicant.pid" \
                >>"$WIFI_LOG" 2>&1 || true
        else
            _nw_log "restore: no boot config ($_nw_rconf) or supplicant binary; skipping restart"
        fi
        _nw_rw=0
        while [ "$_nw_rw" -lt "${WIFI_RESTORE_BOOT_TIMEOUT:-15}" ]; do
            [ "$(_nw_wpa_status_field wpa_state 2>/dev/null)" = "COMPLETED" ] && break
            sleep 1
            _nw_rw=$((_nw_rw + 1))
        done
    fi
    _nw_rstate=$(_nw_wpa_status_field wpa_state 2>/dev/null)
    if [ "$_nw_rstate" = "COMPLETED" ]; then
        # the home/static address must come back for ssh; DHCP as a last resort
        if wifi_apply_static; then
            _nw_log "restore: static $NETREC_IP applied"
        elif wifi_apply_dhcp; then
            _nw_log "restore: DHCP ip=$(_nw_iface_ip) applied"
        else
            _nw_log "restore: no addressing could be applied"
        fi
    else
        _nw_log "restore: supplicant not associated; skipping address setup"
    fi
    _nw_rip=$(_nw_iface_ip)
    _nw_log "restore: done (wpa_state=${_nw_rstate:-unknown} ip=${_nw_rip:-none})"
    if [ "$_nw_rstate" = "COMPLETED" ] && wifi_has_ip; then
        _nw_mark_online || true
        _nw_log "restore: connectivity restored (ONLINE marker set)"
        return 0
    fi
    _nw_log "restore: connectivity NOT restored"
    return 1
}

wifi_connect_worker() { # $1 ssid  $2 security  $3 psk
    _nw_cssid=$1
    _nw_csec=$2
    _nw_cpsk=$3
    _nw_init
    _nw_log "worker: start ssid=$_nw_cssid security=$_nw_csec"
    _nw_cprev=$(_nw_wpa_status_field id 2>/dev/null)
    case "$_nw_cprev" in ''|*[!0-9]*) _nw_cprev="" ;; esac
    _nw_log "worker: previous network id='${_nw_cprev:-none}'"
    _nw_iface_up
    if ! _nw_ensure_supplicant; then
        _nw_worker_fail "$_nw_cssid" ctrl-start-failed
        return 1
    fi

    # ask for a fresh scan and give the supplicant a moment to learn the BSS
    # (select_network also triggers its own scan; this just shortens the wait)
    _nw_wpa scan >/dev/null 2>&1 || true
    _nw_sleep

    _nw_cid=$(_nw_wpa add_network 2>/dev/null | awk 'NR == 1 { print $1 }')
    case "$_nw_cid" in
        ''|*[!0-9]*)
            _nw_worker_fail "$_nw_cssid" add-network-failed
            return 1
            ;;
    esac
    _nw_log "worker: add_network -> id=$_nw_cid"

    if ! _nw_wpa_set "$_nw_cid" ssid "$(_nw_wpa_quote "$_nw_cssid")"; then
        _nw_wpa remove_network "$_nw_cid" >/dev/null 2>&1
        _nw_worker_fail "$_nw_cssid" set-network-failed
        return 1
    fi
    case "$_nw_csec" in
        OPEN)
            _nw_wpa_set "$_nw_cid" key_mgmt NONE ||
                _nw_log "worker: set key_mgmt=NONE failed (continuing)"
            ;;
        WEP)
            _nw_wpa_set "$_nw_cid" key_mgmt NONE || true
            _nw_wpa_set "$_nw_cid" wep_key0 "$(_nw_wpa_quote "$_nw_cpsk")" ||
                _nw_wpa_set "$_nw_cid" wep_key0 "$_nw_cpsk" || true
            _nw_wpa_set "$_nw_cid" wep_tx_keyidx 0 || true
            ;;
        *)
            if ! _nw_wpa_set "$_nw_cid" psk "$(_nw_psk_arg "$_nw_cpsk")"; then
                _nw_wpa remove_network "$_nw_cid" >/dev/null 2>&1
                _nw_worker_fail "$_nw_cssid" set-network-failed
                return 1
            fi
            _nw_wpa_set "$_nw_cid" key_mgmt WPA-PSK ||
                _nw_log "worker: set key_mgmt=WPA-PSK failed (continuing)"
            ;;
    esac

    # NOTE: do not remove the other networks: select_network() only disables
    # them, and we need them for wifi_restore_default() if this attempt fails.
    # Explicitly disable the previously active network too (the fixture/older
    # supplicants log it; select_network also disables other networks).
    if [ -n "$_nw_cprev" ]; then
        _nw_wpa disable_network "$_nw_cprev" >/dev/null 2>&1 || true
    fi

    if ! _nw_wpa select_network "$_nw_cid" >/dev/null 2>&1; then
        _nw_wpa remove_network "$_nw_cid" >/dev/null 2>&1
        # R23: report the failure first so the ctl caller gets the real error
        # promptly, then restore the previous network (which may re-mark online).
        _nw_worker_fail "$_nw_cssid" select-network-failed
        wifi_restore_default "$_nw_cprev" || true
        return 1
    fi
    _nw_log "worker: select_network $_nw_cid, waiting up to ${WIFI_ASSOC_TIMEOUT}s for COMPLETED"

    _nw_cwaited=0
    _nw_cstate=""
    while [ "$_nw_cwaited" -lt "$WIFI_ASSOC_TIMEOUT" ]; do
        _nw_cstate=$(_nw_wpa_status_field wpa_state)
        [ "$_nw_cstate" = "COMPLETED" ] && break
        _nw_sleep
        _nw_cwaited=$((_nw_cwaited + 1))
    done
    if [ "$_nw_cstate" != "COMPLETED" ]; then
        _nw_log "worker: association timeout (last wpa_state=${_nw_cstate:-unknown})"
        _nw_wpa remove_network "$_nw_cid" >/dev/null 2>&1 || true
        _nw_worker_fail "$_nw_cssid" assoc-timeout
        wifi_restore_default "$_nw_cprev" || true
        return 1
    fi
    _nw_log "worker: associated (wpa_state=COMPLETED)"

    # addressing: for the configured home SSIDs keep the static address (so
    # ssh/automation stays reachable across reconnects); otherwise DHCP first,
    # then the netrec.conf static fallback.
    _nw_cip=""
    _nw_csrc=""
    _nw_cstatic_ssid=0
    for _nw_hs in ${NETREC_STATIC_SSIDS:-}; do
        [ "$_nw_hs" = "$_nw_cssid" ] && _nw_cstatic_ssid=1
    done
    if [ "$_nw_cstatic_ssid" = "1" ] && wifi_apply_static; then
        _nw_cip=$(_nw_iface_ip)
        _nw_csrc=static
        _nw_log "worker: static address for home SSID ip=$_nw_cip"
    elif wifi_apply_dhcp; then
        _nw_cip=$(_nw_iface_ip)
        _nw_csrc=dhcp
        _nw_log "worker: DHCP ok ip=$_nw_cip"
    else
        _nw_log "worker: DHCP failed, static fallback $NETREC_IP/$NETREC_PREFIX"
        if wifi_apply_static; then
            _nw_cip=$(_nw_iface_ip)
            _nw_csrc=static
            _nw_log "worker: static fallback ok ip=$_nw_cip"
        fi
    fi
    if [ -z "$_nw_cip" ]; then
        _nw_wpa remove_network "$_nw_cid" >/dev/null 2>&1 || true
        _nw_worker_fail "$_nw_cssid" ip-config-failed
        wifi_restore_default "$_nw_cprev" || true
        return 1
    fi

    wifi_save_profile "$_nw_cssid" "$_nw_csec" "$_nw_cpsk" ||
        _nw_log "worker: saving profile failed (session still connected)"

    # R23 P0-2: disarm the watchdog as soon as the connection is usable, before
    # the GUI observes state=connected.
    _nw_mark_online || true
    _nw_state_set connect "state=connected" "ssid=$_nw_cssid" "error=" \
        "ip=$_nw_cip" "ip_source=$_nw_csrc" "security=$_nw_csec"
    _nw_log "worker: connected ssid=$_nw_cssid ip=$_nw_cip ($_nw_csrc)"
    return 0
}

# Public: connect and wait for the worker (the ctl caller blocks here, the GUI
# backend runs the ctl script asynchronously and polls wifi.state / wifi-status).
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

    _nw_state_set connect "state=connecting" "ssid=$_nw_kssid" "error=" \
        "ip=" "security=$_nw_ksec"
    _nw_log "connect: ssid=$_nw_kssid security=$_nw_ksec iface=$WIFI_IFACE"
    ( wifi_connect_worker "$_nw_kssid" "$_nw_ksec" "$_nw_kpsk" ) \
        </dev/null >>"$WIFI_LOG" 2>&1 &
    _nw_kpid=$!
    printf '%s\n' "$_nw_kpid" >"$WIFI_RUN/wifi.pid" 2>/dev/null || true

    _nw_kwaited=0
    _nw_kstate=""
    while [ "$_nw_kwaited" -lt "$WIFI_CONNECT_DEADLINE" ]; do
        _nw_kstate=$(_nw_state_get "$WIFI_RUN/wifi.state" state)
        case "$_nw_kstate" in
            connected|failed) break ;;
        esac
        _nw_sleep
        _nw_kwaited=$((_nw_kwaited + 1))
    done
    if [ "$_nw_kstate" != "connected" ] && [ "$_nw_kstate" != "failed" ]; then
        kill "$_nw_kpid" 2>/dev/null || true
        _nw_state_set connect "state=failed" "ssid=$_nw_kssid" \
            "error=connect-timeout" "ip=" "security=$_nw_ksec"
        _nw_kstate=failed
        _nw_log "connect: caller deadline (${WIFI_CONNECT_DEADLINE}s) hit, worker killed"
    fi
    rm -f "$WIFI_RUN/wifi.pid" 2>/dev/null || true

    if [ "$_nw_kstate" = "connected" ]; then
        _nw_kip=$(_nw_state_get "$WIFI_RUN/wifi.state" ip)
        printf 'wifi-connect|ok|ssid=%s|ip=%s\n' "$_nw_kssid" "$_nw_kip"
        return 0
    fi
    _nw_kerr=$(_nw_state_get "$WIFI_RUN/wifi.state" error)
    _nw_kerr=${_nw_kerr:-unknown}
    printf 'wifi-connect|fail|error=%s\n' "$_nw_kerr"
    return 1
}

# ---------------------------------------------------------------------------
# disconnect / status / saved profile lookup
# ---------------------------------------------------------------------------
wifi_disconnect() {
    _nw_init
    if _nw_iface_exists; then
        _nw_wpa_ping && { _nw_wpa disconnect >/dev/null 2>&1 || true; }
        _nw_ip_flush
    fi
    _nw_state_set connect "state=disconnected" "ssid=" "error=" "ip="
    _nw_log "disconnect: done"
    printf 'wifi-disconnect|ok\n'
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
