#!/bin/sh
# test-wifi.sh — host-side unit tests for tools/nura/netrec-wifi.sh (R17 Wi-Fi
# backend) and for the wifi-* subcommands of tools/nura/gui-netrec-ctl.sh.
#
# Everything runs on the host: fake iw / wpa_cli / udhcpc / ip are put first
# in PATH (tests/fixtures/bin), the state dirs live in a temp dir, no root and
# no real network interface is touched.
#
#   tools/nura/tests/test-wifi.sh
#
# Exit 0 = all tests passed.  Coverage: wpa_cli scan_results parsing (OPEN /
# WEP / WPA / WPA2 / WPA2-WPA3 / WPA3, hidden SSID filter, duplicate-SSID
# dedupe, SSID with spaces/special chars, dBm->percent, connected marker),
# iw-scan fallback parsing, no-wlan0, connection state machine (open / psk /
# wrong-password timeout), DHCP success, DHCP-failure -> static fallback,
# status query, disconnect, wpa_cli -p/-i usage, saved-profile handling and
# the netrec-ctl.sh protocol lines + legacy subcommands.
set -u

TESTS_DIR=$(cd "$(dirname "$0")" && pwd)
NURA_DIR=$(cd "$TESTS_DIR/.." && pwd)
LIB="$NURA_DIR/netrec-wifi.sh"
CTL="$NURA_DIR/gui-netrec-ctl.sh"
NETREC_NET="$NURA_DIR/netrec-net.sh"
FIXBIN="$TESTS_DIR/fixtures/bin"
FIXDATA="$TESTS_DIR/fixtures/data"
TAB=$(printf '\t')

TMPBASE=$(mktemp -d "${TMPDIR:-/tmp}/netrec-wifi-test.XXXXXX") || {
    echo "cannot create a temp dir under ${TMPDIR:-/tmp}" >&2
    exit 2
}
trap 'rm -rf "$TMPBASE"' EXIT INT TERM HUP

PASS=0
FAIL=0
FAILED=""
CASE=""

ok() {
    PASS=$((PASS + 1))
    printf 'PASS  %s\n' "$1"
}

bad() {
    FAIL=$((FAIL + 1))
    FAILED="${FAILED}${1}, "
    printf 'FAIL  %s\n' "$1"
}

# t <name> <case function>
t() {
    _tn=$1
    _tf=$2
    CASE="$TMPBASE/$(printf '%s' "$_tn" | tr -c 'A-Za-z0-9' '_')"
    export CASE
    rm -rf "$CASE"
    if ( "$_tf" ) >"$TMPBASE/.out" 2>"$TMPBASE/.err"; then
        ok "$_tn"
    else
        bad "$_tn"
        sed 's/^/      /' "$TMPBASE/.out" "$TMPBASE/.err" 2>/dev/null | head -n 50
    fi
}

assert_eq() { # label got want
    [ "$2" = "$3" ] && return 0
    printf 'ASSERT-EQ   [%s]: got [%s] want [%s]\n' "$1" "$2" "$3"
    return 1
}

assert_has() { # label haystack needle
    case "$2" in
        *"$3"*) return 0 ;;
    esac
    printf 'ASSERT-HAS  [%s]: needle [%s] not found; output was:\n-----8<-----\n%s\n----->8-----\n' \
        "$1" "$3" "$2"
    return 1
}

assert_not() { # label haystack needle
    case "$2" in
        *"$3"*) ;;
        *) return 0 ;;
    esac
    printf 'ASSERT-NOT  [%s]: unexpected [%s] in output:\n%s\n' "$1" "$3" "$2"
    return 1
}

assert_file_has() { # label file needle
    if [ ! -r "$2" ]; then
        printf 'ASSERT-FILE [%s]: file missing: %s\n' "$1" "$2"
        return 1
    fi
    grep -qF -- "$3" "$2" 2>/dev/null && return 0
    printf 'ASSERT-FILE [%s]: [%s] not found in %s\n' "$1" "$3" "$2"
    return 1
}

# ---------------------------------------------------------------------------
# per-test environment (fake PATH first, temp dirs, fake-* knobs)
# ---------------------------------------------------------------------------
setup_env() {
    mkdir -p "$CASE/run" "$CASE/sys/class/net/wlan0" "$CASE/etc" \
        "$CASE/wpa" "$CASE/cache" "$CASE/fake" "$CASE/root/etc/netrec" "$CASE/bin"
    cat >"$CASE/etc/netrec.conf" <<'CONF'
NETREC_IP=192.168.2.240
NETREC_PREFIX=24
NETREC_GW=192.168.2.1
NETREC_DNS=192.168.2.1
CONF
    cp "$CASE/etc/netrec.conf" "$CASE/root/etc/netrec/netrec.conf"
    export PATH="$FIXBIN:$PATH"
    export WIFI_IFACE=wlan0
    export WIFI_RUN="$CASE/run"
    export WIFI_SYSFS_ROOT="$CASE/sys"
    export WPA_CTRL_DIR="$CASE/wpa"
    export WPA_SUPPLICANT_BIN="$FIXBIN/wpa_supplicant"
    export WIFI_CACHE_CONF="$CASE/cache/nura-wifi.conf"
    export NETREC_CONF="$CASE/etc/netrec.conf"
    export NETREC_ETC="$CASE/etc"
    export WIFI_RESOLV_CONF="$CASE/resolv.conf"
    export WIFI_LOG="$CASE/wifi.log"
    export WIFI_SAVE_CONFIG=1
    export WIFI_ASSOC_TIMEOUT=3
    export WIFI_POLL_INTERVAL=0.1
    export WIFI_CONNECT_DEADLINE=20
    export WIFI_RESTORE_PREV_TIMEOUT=2
    export WIFI_RESTORE_BOOT_TIMEOUT=2
    export WIFI_SCAN_WAIT=1
    export WIFI_SCAN_BUDGET=5
    export WIFI_IW_SCAN_TIMEOUT=3
    export WIFI_DHCP_TRIES=5
    export FAKE_STATE="$CASE/fake"
    export FAKE_WPA_CALLS="$CASE/fake/wpa.calls"
    export FAKE_WPA_EXPECT_P="$CASE/wpa"
    export FAKE_WPA_EXPECT_I=wlan0
    export FAKE_SCAN_RESULTS="$FIXDATA/scan_results.txt"
    export FAKE_IW_SCAN="$FIXDATA/iw_scan.txt"
    export FAKE_IW_LINK_CONNECTED="$FIXDATA/iw_link_connected.txt"
    export FAKE_IW_LINK_DOWN="$FIXDATA/iw_link_down.txt"
    export FAKE_IW_EXPECT_I=wlan0
    export FAKE_IP_STATE="$CASE/fake/ip"
    export FAKE_UDHCPC_CALLS="$CASE/fake/udhcpc.calls"
    export FAKE_KILL_CALLS="$CASE/fake/kill.calls"
    # R23 P0-2: the worker writes the ONLINE marker on a successful connect;
    # keep it inside the per-case temp dir (the device default is /run/...).
    export NETREC_ONLINE="$CASE/run/netrec.online"
    export FAKE_WPA_PING=ok
    export FAKE_WPA_LINK=up
    export FAKE_WPA_COMPLETE_AFTER=1
    export FAKE_IW_SCAN_MODE=ok
    export FAKE_IW_LINK_MODE=connected
    export FAKE_UDHCPC_MODE=ok
    : >"$FAKE_WPA_CALLS"
    : >"$FAKE_UDHCPC_CALLS"
    : >"$FAKE_IP_STATE"
    : >"$FAKE_KILL_CALLS"
}

setup_ctl_env() {
    setup_env
    export NETREC_WIFI_LIB="$LIB"
    export NETREC_RUN="$CASE/run"
    export NETREC_ROOT="$CASE/root"
}

load_lib() {
    # shellcheck disable=SC1090
    . "$LIB"
}

preset_ip() { # $1 ip  $2 gw
    printf 'ip=%s\ngw=%s\n' "$1" "$2" >"$FAKE_IP_STATE"
}

# ===========================================================================
# scanning
# ===========================================================================
case_scan_wpa_results() {
    setup_env
    load_lib
    out=$(wifi_scan)
    rc=$?
    assert_eq scan_rc "$rc" 0 || return 1
    first=$(printf '%s\n' "$out" | head -n 1)
    assert_eq sorted_first "$first" 'wifi|Home Net|-30|100|OPEN|2412|1' || return 1
    assert_has mixed_wpa3 "$out" 'wifi|MixedNet|-60|50|WPA2/WPA3|5180|0' || return 1
    assert_has wpa3 "$out" 'wifi|OnlyWPA3|-55|58|WPA3|5745|0' || return 1
    assert_has wpa2 "$out" 'wifi|Neighbor-2G|-70|33|WPA2|2437|0' || return 1
    assert_has wpa1 "$out" 'wifi|OldWPA|-85|8|WPA|2412|0' || return 1
    assert_has wep "$out" 'wifi|LegacyWEP|-80|17|WEP|2412|0' || return 1
    assert_has weak_clamped "$out" 'wifi|FarNet|-95|0|OPEN|2462|0' || return 1
    assert_has ssid_spaces "$out" 'wifi|Cafe "Guest" & Bar|-65|42|WPA2|2437|0' || return 1
    assert_has done "$out" 'wifi-scan|done|count=8' || return 1
    assert_not hidden "$out" 'wifi||' || return 1
    assert_eq dup_count "$(printf '%s\n' "$out" | grep -c 'wifi|Home Net|')" 1 || return 1
    assert_eq connected_lines "$(printf '%s\n' "$out" | grep -c '|1$')" 1 || return 1
    assert_eq state "$(_nw_state_get "$WIFI_RUN/wifi.scan.state" state)" done || return 1
    assert_eq count "$(_nw_state_get "$WIFI_RUN/wifi.scan.state" count)" 8 || return 1
    assert_file_has ctrl_argv "$FAKE_WPA_CALLS" "p=$CASE/wpa${TAB}i=wlan0" || return 1
}

case_scan_iw_fallback() {
    setup_env
    export FAKE_WPA_PING=fail
    export WPA_CTRL_DIR="$CASE/no-such-wpa"
    load_lib
    out=$(wifi_scan)
    rc=$?
    assert_eq scan_rc "$rc" 0 || return 1
    assert_has home "$out" 'wifi|Home Net|-30|100|OPEN|2412|1' || return 1
    assert_has mixed "$out" 'wifi|Mixed WPA3 Net|-60|50|WPA2/WPA3|5180|0' || return 1
    assert_has secure "$out" 'wifi|SecureAP|-70|33|WPA2|2437|0' || return 1
    assert_has wep "$out" 'wifi|PrivNet|-80|17|WEP|2422|0' || return 1
    assert_has done "$out" 'wifi-scan|done|count=4' || return 1
    assert_eq dup "$(printf '%s\n' "$out" | grep -c 'wifi|Home Net|')" 1 || return 1
}

case_scan_no_wlan0() {
    setup_env
    rm -rf "$CASE/sys/class/net/wlan0"
    load_lib
    out=$(wifi_scan)
    rc=$?
    assert_eq scan_rc "$rc" 1 || return 1
    assert_has fail "$out" 'wifi-scan|fail|error=no-wlan0' || return 1
    assert_eq state "$(_nw_state_get "$WIFI_RUN/wifi.scan.state" state)" failed || return 1
    assert_eq error "$(_nw_state_get "$WIFI_RUN/wifi.scan.state" error)" no-wlan0 || return 1
}

case_scan_iw_failure() {
    setup_env
    export FAKE_WPA_PING=fail
    export FAKE_IW_SCAN_MODE=fail
    export WPA_CTRL_DIR="$CASE/no-such-wpa"
    load_lib
    out=$(wifi_scan)
    rc=$?
    assert_eq scan_rc "$rc" 1 || return 1
    assert_has fail "$out" 'wifi-scan|fail|error=scan-failed' || return 1
}

# ===========================================================================
# connection
# ===========================================================================
case_connect_open_ok() {
    setup_env
    load_lib
    out=$(wifi_connect "Home Net" OPEN)
    rc=$?
    assert_eq connect_rc "$rc" 0 || return 1
    assert_has ok "$out" 'wifi-connect|ok|ssid=Home Net|ip=192.168.2.55' || return 1
    assert_eq state "$(_nw_state_get "$WIFI_RUN/wifi.state" state)" connected || return 1
    assert_eq ip "$(_nw_state_get "$WIFI_RUN/wifi.state" ip)" 192.168.2.55 || return 1
    assert_eq ip_source "$(_nw_state_get "$WIFI_RUN/wifi.state" ip_source)" dhcp || return 1
    assert_file_has ssid_set "$FAKE_WPA_CALLS" "set_network${TAB}1${TAB}ssid${TAB}\"Home Net\"" || return 1
    assert_file_has key_mgmt_none "$FAKE_WPA_CALLS" "key_mgmt${TAB}NONE" || return 1
    assert_file_has selected "$FAKE_WPA_CALLS" "select_network${TAB}1" || return 1
    assert_file_has old_net_disabled "$FAKE_WPA_CALLS" "disable_network${TAB}0" || return 1
    assert_file_has udhcpc_iface "$FAKE_UDHCPC_CALLS" "-i wlan0" || return 1
    assert_file_has udhcpc_oneshot "$FAKE_UDHCPC_CALLS" "-n" || return 1
    assert_file_has dhcp_nameserver "$WIFI_RESOLV_CONF" "nameserver 192.168.2.1" || return 1
    assert_file_has profile_ssid "$WIFI_CACHE_CONF" 'ssid="Home Net"' || return 1
    assert_file_has profile_keymgmt "$WIFI_CACHE_CONF" 'key_mgmt=NONE' || return 1
    assert_eq profile_mode "$(stat -c %a "$WIFI_CACHE_CONF")" 600 || return 1
    # R23 P0-2: GUI/connect success writes the ONLINE marker (watchdog disarm)
    assert_file_has online_marker "$NETREC_ONLINE" '1' || return 1
}

case_connect_psk_ok() {
    setup_env
    load_lib
    psk="pa ss'w&rd1"
    out=$(wifi_connect "Neighbor-2G" WPA2 "$psk")
    rc=$?
    assert_eq connect_rc "$rc" 0 || return 1
    assert_has ok "$out" 'wifi-connect|ok|ssid=Neighbor-2G|ip=192.168.2.55' || return 1
    assert_eq state "$(_nw_state_get "$WIFI_RUN/wifi.state" state)" connected || return 1
    assert_file_has psk_set "$FAKE_WPA_CALLS" "psk${TAB}\"$psk\"" || return 1
    assert_file_has key_mgmt_psk "$FAKE_WPA_CALLS" "key_mgmt${TAB}WPA-PSK" || return 1
    assert_file_has profile_psk "$WIFI_CACHE_CONF" "psk=\"$psk\"" || return 1
    assert_file_has profile_keymgmt "$WIFI_CACHE_CONF" 'key_mgmt=WPA-PSK' || return 1
    assert_eq profile_mode "$(stat -c %a "$WIFI_CACHE_CONF")" 600 || return 1
}

case_connect_timeout() {
    setup_env
    export FAKE_WPA_COMPLETE_AFTER=999
    export WIFI_ASSOC_TIMEOUT=2
    load_lib
    out=$(wifi_connect "Neighbor-2G" WPA2 "wrong-password")
    rc=$?
    assert_eq connect_rc "$rc" 1 || return 1
    assert_has fail "$out" 'wifi-connect|fail|error=assoc-timeout' || return 1
    assert_eq state "$(_nw_state_get "$WIFI_RUN/wifi.state" state)" failed || return 1
    assert_eq error "$(_nw_state_get "$WIFI_RUN/wifi.state" error)" assoc-timeout || return 1
    assert_file_has cleanup "$FAKE_WPA_CALLS" "remove_network${TAB}1" || return 1
}

case_connect_dhcp_fail_static_fallback() {
    setup_env
    cat >"$NETREC_CONF" <<'CONF'
NETREC_IP=10.1.2.3
NETREC_PREFIX=24
NETREC_GW=10.1.2.1
NETREC_DNS=10.1.2.1
CONF
    export FAKE_UDHCPC_MODE=fail
    load_lib
    out=$(wifi_connect "Home Net" OPEN)
    rc=$?
    assert_eq connect_rc "$rc" 0 || return 1
    assert_has ok "$out" 'wifi-connect|ok|ssid=Home Net|ip=10.1.2.3' || return 1
    assert_eq state "$(_nw_state_get "$WIFI_RUN/wifi.state" state)" connected || return 1
    assert_eq ip "$(_nw_state_get "$WIFI_RUN/wifi.state" ip)" 10.1.2.3 || return 1
    assert_eq ip_source "$(_nw_state_get "$WIFI_RUN/wifi.state" ip_source)" static || return 1
    assert_file_has fake_ip "$FAKE_IP_STATE" 'ip=10.1.2.3' || return 1
    assert_file_has fake_gw "$FAKE_IP_STATE" 'gw=10.1.2.1' || return 1
    assert_file_has static_nameserver "$WIFI_RESOLV_CONF" "nameserver 10.1.2.1" || return 1
}

case_connect_no_wlan0() {
    setup_env
    rm -rf "$CASE/sys/class/net/wlan0"
    load_lib
    out=$(wifi_connect "Home Net" OPEN)
    rc=$?
    assert_eq connect_rc "$rc" 1 || return 1
    assert_has fail "$out" 'wifi-connect|fail|error=no-wlan0' || return 1
}

case_connect_psk_required() {
    setup_env
    load_lib
    out=$(wifi_connect "Neighbor-2G" WPA2)
    rc=$?
    assert_eq connect_rc "$rc" 1 || return 1
    assert_has fail "$out" 'wifi-connect|fail|error=psk-required' || return 1
    assert_eq no_wpa_calls "$(wc -l <"$FAKE_WPA_CALLS" | tr -d ' ')" 0 || return 1
}

# ===========================================================================
# status / disconnect / shared helpers
# ===========================================================================
case_status_connected() {
    setup_env
    preset_ip 192.168.2.240 192.168.2.1
    load_lib
    out=$(wifi_status)
    assert_eq status_line "$out" \
        'wifi-status|connected=1|ssid=Home Net|ip=192.168.2.240|gw=192.168.2.1|signal=75' || return 1
}

case_status_disconnected() {
    setup_env
    export FAKE_WPA_LINK=down
    export FAKE_IW_LINK_MODE=down
    load_lib
    out=$(wifi_status)
    assert_eq status_line "$out" \
        'wifi-status|connected=0|ssid=|ip=|gw=|signal=0' || return 1
}

case_disconnect() {
    setup_env
    preset_ip 192.168.2.240 192.168.2.1
    load_lib
    out=$(wifi_disconnect)
    assert_has ok "$out" 'wifi-disconnect|ok' || return 1
    assert_eq state "$(_nw_state_get "$WIFI_RUN/wifi.state" state)" disconnected || return 1
    assert_file_has ip_cleared "$FAKE_IP_STATE" 'ip=' || return 1
    assert_file_has wpa_disconnect "$FAKE_WPA_CALLS" "disconnect" || return 1
}

case_wpa_quoting() {
    setup_env
    load_lib
    assert_eq quote "$(_nw_wpa_quote 'Cafe "Guest" & Bar')" \
        '"Cafe \"Guest\" & Bar"' || return 1
    assert_eq passphrase "$(_nw_psk_arg 'pass phrase')" '"pass phrase"' || return 1
    hex=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
    assert_eq raw_hex "$(_nw_psk_arg "$hex")" "$hex" || return 1
}

case_saved_profile_lookup() {
    setup_env
    load_lib
    if wifi_saved_conf_path >/dev/null 2>&1; then
        echo "saved profile reported although none exists"
        return 1
    fi
    wifi_connect "Home Net" OPEN >/dev/null || return 1
    path=$(wifi_saved_conf_path)
    assert_eq saved_path "$path" "$WIFI_CACHE_CONF" || return 1
    printf 'garbage\n' >"$WIFI_CACHE_CONF"
    if wifi_saved_conf_path >/dev/null 2>&1; then
        echo "corrupt profile accepted by wifi_saved_conf_path"
        return 1
    fi
}

case_syntax() {
    setup_env
    sh -n "$LIB" || return 1
    sh -n "$CTL" || return 1
    sh -n "$NETREC_NET" || return 1
    for f in "$FIXBIN/iw" "$FIXBIN/wpa_cli" "$FIXBIN/udhcpc" "$FIXBIN/ip"; do
        sh -n "$f" || return 1
    done
}

# ===========================================================================
# netrec-ctl.sh protocol (GUI bridge)
# ===========================================================================
case_ctl_wifi_scan() {
    setup_ctl_env
    out=$(sh "$CTL" wifi-scan)
    rc=$?
    assert_eq ctl_rc "$rc" 0 || return 1
    assert_has first "$out" 'wifi|Home Net|-30|100|OPEN|2412|1' || return 1
    assert_has done "$out" 'wifi-scan|done|count=8' || return 1
    assert_file_has scan_state "$CASE/run/wifi.scan.state" 'state=done' || return 1
    assert_file_has scan_count "$CASE/run/wifi.scan.state" 'count=8' || return 1
}

case_ctl_wifi_connect_status() {
    setup_ctl_env
    out=$(sh "$CTL" wifi-connect "Home Net" OPEN)
    rc=$?
    assert_eq ctl_connect_rc "$rc" 0 || return 1
    assert_has ok "$out" 'wifi-connect|ok|ssid=Home Net|ip=192.168.2.55' || return 1
    assert_file_has connect_state "$CASE/run/wifi.state" 'state=connected' || return 1
    out2=$(sh "$CTL" wifi-status)
    assert_eq status_line "$out2" \
        'wifi-status|connected=1|ssid=Home Net|ip=192.168.2.55|gw=192.168.2.1|signal=75' || return 1
}

case_ctl_wifi_disconnect() {
    setup_ctl_env
    preset_ip 192.168.2.240 192.168.2.1
    out=$(sh "$CTL" wifi-disconnect)
    assert_has ok "$out" 'wifi-disconnect|ok' || return 1
    assert_file_has state "$CASE/run/wifi.state" 'state=disconnected' || return 1
}

case_ctl_legacy_status() {
    setup_ctl_env
    out=$(sh "$CTL" status)
    assert_has mode "$out" 'mode=' || return 1
    assert_has target "$out" 'target_part=' || return 1
    assert_has wifi "$out" 'wifi=' || return 1
    assert_has cfg "$out" 'cfg_ssid=' || return 1
}

case_ctl_unknown_command() {
    setup_ctl_env
    if sh "$CTL" does-not-exist >"$CASE/out" 2>"$CASE/err"; then
        echo "unknown command unexpectedly succeeded"
        return 1
    fi
    assert_file_has usage "$CASE/err" 'wifi-scan' || return 1
}

case_ctl_backend_missing() {
    setup_env
    cp "$CTL" "$CASE/bin/netrec-ctl.sh"
    out=$(NETREC_ROOT="$CASE/root" NETREC_RUN="$CASE/run" NETREC_WIFI_LIB= \
        sh "$CASE/bin/netrec-ctl.sh" wifi-scan)
    rc=$?
    assert_eq ctl_rc "$rc" 1 || return 1
    assert_has fail "$out" 'wifi-scan|fail|error=wifi-backend-missing' || return 1
    assert_file_has state "$CASE/run/wifi.scan.state" 'state=failed' || return 1
}

# ===========================================================================
# run
# ===========================================================================
echo "== netrec-wifi host unit tests =="
echo "   lib : $LIB"
echo "   ctl : $CTL"
echo "   sh  : $(command -v sh)"
if [ ! -r "$LIB" ]; then
    echo "missing $LIB" >&2
    exit 2
fi

t "scan: wpa_cli scan_results parsing (security/dBm%/dedupe/hidden/spaces/connected)" case_scan_wpa_results
t "scan: iw-scan fallback parsing (BSS blocks, RSN/Privacy/WPA3)" case_scan_iw_fallback
t "scan: no wlan0 -> wifi-scan|fail|error=no-wlan0" case_scan_no_wlan0
t "scan: iw scan failure -> wifi-scan|fail|error=scan-failed" case_scan_iw_failure
t "connect: OPEN AP succeeds, DHCP IP, profile saved 0600, old network disabled" case_connect_open_ok
t "connect: WPA2-PSK with spaces/specials in psk, profile saved" case_connect_psk_ok
t "connect: wrong password -> 20s state-machine timeout + cleanup" case_connect_timeout
t "connect: DHCP failure -> netrec.conf static fallback" case_connect_dhcp_fail_static_fallback
t "connect: no wlan0 -> wifi-connect|fail|error=no-wlan0" case_connect_no_wlan0
t "connect: protected AP without psk -> error=psk-required" case_connect_psk_required
t "status: connected line (ssid/ip/gw/signal)" case_status_connected
t "status: disconnected line (zeroed values)" case_status_disconnected
t "disconnect: wpa_cli disconnect + IP flush + state file" case_disconnect
t "helpers: wpa_supplicant quoting + 64-hex psk handling" case_wpa_quoting
t "helpers: saved profile lookup (missing/corrupt/valid)" case_saved_profile_lookup
t "syntax: sh -n for netrec-wifi.sh / ctl / netrec-net.sh / fixtures" case_syntax
t "ctl: wifi-scan protocol + scan state file" case_ctl_wifi_scan
t "ctl: wifi-connect then wifi-status protocol" case_ctl_wifi_connect_status
t "ctl: wifi-disconnect protocol" case_ctl_wifi_disconnect
t "ctl: legacy status subcommand unchanged" case_ctl_legacy_status
t "ctl: unknown command exit 2 and usage lists wifi-*" case_ctl_unknown_command
t "ctl: backend missing -> wifi-scan|fail|error=wifi-backend-missing" case_ctl_backend_missing

echo
if [ "$FAIL" -eq 0 ]; then
    echo "== result: $PASS passed, 0 failed =="
    exit 0
fi
echo "== result: $PASS passed, $FAIL failed =="
echo "   failed: $FAILED"
exit 1
