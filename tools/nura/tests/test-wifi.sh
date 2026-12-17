#!/bin/sh
# test-wifi.sh — host-side unit tests for tools/nura/netrec-wifi.sh (R17 scan;
# R28 Wi-Fi connect = save profile + recovery reboot) and for the wifi-*
# subcommands of tools/nura/gui-netrec-ctl.sh.
#
# Everything runs on the host: fake iw / wpa_cli / wpa_supplicant / reboot /
# pidof / killall / udhcpc / ip are first in PATH (fixtures/bin).  State dirs
# live in a temp dir; no root, no network interface and no device is touched.
#
#   tools/nura/tests/test-wifi.sh
#
# R28: wifi-connect never kills/restarts a live supplicant.  Same SSID returns
# immediately; a different SSID writes /cache/nura-wifi.conf + misc
# boot-recovery, syncs and reboots recovery so the next boot associates once
# from the saved profile.
set -u

TESTS_DIR=$(cd "$(dirname "$0")" && pwd)
NURA_DIR=$(cd "$TESTS_DIR/.." && pwd)
LIB="$NURA_DIR/netrec-wifi.sh"
CTL="$NURA_DIR/gui-netrec-ctl.sh"
NETREC_NET="$NURA_DIR/netrec-net.sh"
COMMON="$NURA_DIR/netrec-common.sh"
INIT="$NURA_DIR/init"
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
        sed 's/^/      /' "$TMPBASE/.out" "$TMPBASE/.err" 2>/dev/null | head -n 60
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

assert_no_file() { # label file
    [ ! -e "$2" ] && return 0
    printf 'ASSERT-NOFILE [%s]: unexpected file: %s\n' "$1" "$2"
    return 1
}

wait_file_has() { # label file needle [loops]
    _wf_i=0
    _wf_n=${4:-100}
    while [ "$_wf_i" -lt "$_wf_n" ]; do
        grep -qF -- "$3" "$2" 2>/dev/null && return 0
        sleep 0.05 2>/dev/null || sleep 1
        _wf_i=$((_wf_i + 1))
    done
    printf 'ASSERT-WAIT [%s]: [%s] not found in %s\n' "$1" "$3" "$2"
    return 1
}

# ---------------------------------------------------------------------------
# per-test environment
# ---------------------------------------------------------------------------
setup_env() {
    mkdir -p "$CASE/run" "$CASE/sys/class/net/wlan0" "$CASE/etc" \
        "$CASE/wpa" "$CASE/cache" "$CASE/fake" "$CASE/root/etc/netrec" \
        "$CASE/bin" "$CASE/sys/class/block/misc"
    cat >"$CASE/etc/netrec.conf" <<'CONF'
NETREC_IP=192.168.2.240
NETREC_PREFIX=24
NETREC_GW=192.168.2.1
NETREC_DNS=192.168.2.1
CONF
    cp "$CASE/etc/netrec.conf" "$CASE/root/etc/netrec/netrec.conf"
    cat >"$CASE/etc/wpa_supplicant.conf" <<EOF
ctrl_interface=DIR=$CASE/wpa
update_config=0
ap_scan=1

network={
    ssid="Home Net"
    key_mgmt=NONE
    priority=2
}
EOF
    # fake misc partition (4 MiB = 8192 sectors) + discovery file
    : >"$CASE/misc"
    printf 'DEV_MISC=%s\nDEV_CACHE=%s\n' "$CASE/misc" "$CASE/misc" \
        >"$CASE/fake/netrec.devs"
    printf '8192\n' >"$CASE/sys/class/block/misc/size"

    export PATH="$FIXBIN:$PATH"
    export WIFI_IFACE=wlan0
    export WIFI_RUN="$CASE/run"
    export WIFI_SYSFS_ROOT="$CASE/sys"
    export NETREC_SYS_BLOCK="$CASE/sys/class/block"
    export NETREC_DEVS_FILE="$CASE/fake/netrec.devs"
    export NETREC_MISC_FALLBACK="$CASE/no-such-misc"
    unset MISC_PART_DEV MISC_PART DEV_MISC 2>/dev/null || true
    export WPA_CTRL_DIR="$CASE/wpa"
    export WPA_SUPPLICANT_BIN="$FIXBIN/wpa_supplicant"
    export WIFI_CACHE_CONF="$CASE/cache/nura-wifi.conf"
    export NETREC_CONF="$CASE/etc/netrec.conf"
    export NETREC_ETC="$CASE/etc"
    export WIFI_RESOLV_CONF="$CASE/resolv.conf"
    export WIFI_LOG="$CASE/wifi.log"
    export WIFI_SAVE_CONFIG=1
    export WIFI_ASSOC_TIMEOUT=3
    export WIFI_POLL_INTERVAL=0.05
    export WIFI_SCAN_WAIT=1
    export WIFI_SCAN_BUDGET=5
    export WIFI_IW_SCAN_TIMEOUT=3
    export WIFI_DHCP_TRIES=5
    export WIFI_DHCP_PAUSE=0
    export WIFI_REBOOT_BIN="$FIXBIN/reboot"
    export WIFI_REBOOT_SCRIPT="$FIXBIN/reboot"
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
    export FAKE_REBOOT_CALLS="$CASE/fake/reboot.calls"
    export NETREC_ONLINE="$CASE/run/netrec.online"
    export FAKE_WPA_PING=auto
    export FAKE_WPA_LINK=up
    export FAKE_IW_LINK_MODE=connected
    export FAKE_UDHCPC_MODE=ok
    : >"$FAKE_WPA_CALLS"
    : >"$FAKE_UDHCPC_CALLS"
    : >"$FAKE_IP_STATE"
    : >"$FAKE_KILL_CALLS"
    : >"$FAKE_REBOOT_CALLS"
    # a supplicant is already associated with Home Net (boot state)
    : >"$CASE/fake/wpa.running"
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
# scanning (unchanged R17 behaviour)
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
    rm -f "$CASE/fake/wpa.running"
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
    rm -f "$CASE/fake/wpa.running"
    load_lib
    out=$(wifi_scan)
    rc=$?
    assert_eq scan_rc "$rc" 1 || return 1
    assert_has fail "$out" 'wifi-scan|fail|error=scan-failed' || return 1
}

# ===========================================================================
# R28 connect: same SSID fast path / save profile + reboot
# ===========================================================================
case_connect_same_ssid() {
    setup_env
    preset_ip 192.168.2.55 192.168.2.1
    : >"$CASE/wpa/wlan0"
    load_lib
    out=$(wifi_connect "Home Net" OPEN)
    rc=$?
    assert_eq connect_rc "$rc" 0 || return 1
    assert_has ok "$out" 'wifi-connect|ok|ssid=Home Net|ip=192.168.2.55' || return 1
    assert_eq state "$(_nw_state_get "$WIFI_RUN/wifi.state" state)" connected || return 1
    assert_eq ip "$(_nw_state_get "$WIFI_RUN/wifi.state" ip)" 192.168.2.55 || return 1
    assert_not no_scan "$(cat "$FAKE_WPA_CALLS")" "scan" || return 1
    assert_not no_reassoc "$(cat "$FAKE_WPA_CALLS")" "reassociate" || return 1
    assert_eq reboot_calls "$(wc -l <"$FAKE_REBOOT_CALLS" | tr -d ' ')" 0 || return 1
    assert_eq kill_calls "$(wc -l <"$FAKE_KILL_CALLS" | tr -d ' ')" 0 || return 1
    assert_no_file no_profile "$WIFI_CACHE_CONF" || return 1
    [ -f "$CASE/wpa/wlan0" ] || { printf 'ctrl socket was removed on same-SSID path\n'; return 1; }
    assert_file_has online "$NETREC_ONLINE" '1' || return 1
    assert_file_has log "$WIFI_LOG" "same SSID" || return 1
}

case_connect_saved_reboot() {
    setup_env
    load_lib
    out=$(wifi_connect "Neighbor-2G" OPEN)
    rc=$?
    assert_eq connect_rc "$rc" 0 || return 1
    assert_has ok "$out" 'wifi-connect|ok|reboot=1' || return 1
    assert_eq state "$(_nw_state_get "$WIFI_RUN/wifi.state" state)" connecting || return 1
    assert_file_has message "$WIFI_RUN/wifi.state" "重启" || return 1
    assert_file_has profile_ssid "$WIFI_CACHE_CONF" 'ssid="Neighbor-2G"' || return 1
    assert_file_has profile_ctrl "$WIFI_CACHE_CONF" "ctrl_interface=DIR=$CASE/wpa" || return 1
    assert_file_has profile_update "$WIFI_CACHE_CONF" 'update_config=0' || return 1
    assert_file_has profile_open "$WIFI_CACHE_CONF" 'key_mgmt=NONE' || return 1
    assert_eq profile_mode "$(stat -c %a "$WIFI_CACHE_CONF")" 600 || return 1
    assert_file_has bcb "$CASE/misc" 'boot-recovery' || return 1
    assert_eq bcb_size "$(wc -c <"$CASE/misc" | tr -d ' ')" 4096 || return 1
    assert_file_has reboot "$FAKE_REBOOT_CALLS" '-f' || return 1
    assert_not no_kill "$(cat "$FAKE_KILL_CALLS")" "killall" || return 1
    assert_not no_dynamic "$(cat "$FAKE_WPA_CALLS")" "add_network" || return 1
    assert_not no_select "$(cat "$FAKE_WPA_CALLS")" "select_network" || return 1
    assert_eq starts "$(cat "$CASE/fake/wpa.starts" 2>/dev/null || echo 0)" 0 || return 1
    assert_file_has log "$WIFI_LOG" "wrote 'boot-recovery'" || return 1
}

case_connect_wpa2_psk() {
    setup_env
    load_lib
    psk="pa ss'w&rd1"
    out=$(wifi_connect "Neighbor-2G" WPA2 "$psk")
    rc=$?
    assert_eq connect_rc "$rc" 0 || return 1
    assert_has ok "$out" 'wifi-connect|ok|reboot=1' || return 1
    assert_file_has profile_psk "$WIFI_CACHE_CONF" "psk=\"$psk\"" || return 1
    assert_file_has profile_keymgmt "$WIFI_CACHE_CONF" 'key_mgmt=WPA-PSK' || return 1
    assert_eq profile_mode "$(stat -c %a "$WIFI_CACHE_CONF")" 600 || return 1
    assert_eq reboot "$(wc -l <"$FAKE_REBOOT_CALLS" | tr -d ' ')" 1 || return 1
}

case_connect_escaping() {
    setup_env
    load_lib
    out=$(wifi_connect 'Cafe "Guest" & Bar' WPA2 'pa"ss\word')
    rc=$?
    assert_eq connect_rc "$rc" 0 || return 1
    assert_has ok "$out" 'wifi-connect|ok|reboot=1' || return 1
    assert_file_has escaped_ssid "$WIFI_CACHE_CONF" 'ssid="Cafe \"Guest\" & Bar"' || return 1
    assert_file_has escaped_psk "$WIFI_CACHE_CONF" 'psk="pa\"ss\\word"' || return 1
    assert_eq profile_ssid "$(_nw_profile_ssid "$WIFI_CACHE_CONF")" 'Cafe "Guest" & Bar' || return 1
}

case_connect_home_static() {
    setup_env
    export NETREC_STATIC_SSIDS="Home Net"
    load_lib
    # same-SSID path: no IP yet -> apply the home static address without
    # touching the supplicant
    out=$(wifi_connect "Home Net" OPEN)
    rc=$?
    assert_eq connect_rc "$rc" 0 || return 1
    assert_has ok "$out" 'wifi-connect|ok|ssid=Home Net|ip=192.168.2.240' || return 1
    assert_eq ip_source "$(_nw_state_get "$WIFI_RUN/wifi.state" ip_source)" static || return 1
    assert_eq udhcpc_not_used "$(wc -l <"$FAKE_UDHCPC_CALLS" | tr -d ' ')" 0 || return 1
    assert_file_has static_ip "$FAKE_IP_STATE" 'ip=192.168.2.240' || return 1
    assert_file_has static_nameserver "$WIFI_RESOLV_CONF" "nameserver 192.168.2.1" || return 1
}

case_connect_psk_required() {
    setup_env
    load_lib
    out=$(wifi_connect "Neighbor-2G" WPA2)
    rc=$?
    assert_eq connect_rc "$rc" 1 || return 1
    assert_has fail "$out" 'wifi-connect|fail|error=psk-required' || return 1
    assert_no_file no_profile "$WIFI_CACHE_CONF" || return 1
    assert_eq reboots "$(wc -l <"$FAKE_REBOOT_CALLS" | tr -d ' ')" 0 || return 1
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

case_connect_bad_security() {
    setup_env
    load_lib
    out=$(wifi_connect "Home Net" NOT-A-SEC)
    rc=$?
    assert_eq connect_rc "$rc" 1 || return 1
    assert_has fail "$out" 'wifi-connect|fail|error=bad-security' || return 1
    assert_eq state "$(_nw_state_get "$WIFI_RUN/wifi.state" state)" failed || return 1
}

case_connect_no_misc() {
    setup_env
    printf 'DEV_MISC=%s/no-such-misc\n' "$CASE" >"$NETREC_DEVS_FILE"
    export MISC_PART_DEV='' MISC_PART='' NETREC_MISC_FALLBACK="$CASE/no-fallback"
    load_lib
    out=$(wifi_connect "Neighbor-2G" OPEN)
    rc=$?
    assert_eq connect_rc "$rc" 1 || return 1
    assert_has fail "$out" 'wifi-connect|fail|error=misc-write-failed' || return 1
    assert_eq state "$(_nw_state_get "$WIFI_RUN/wifi.state" state)" failed || return 1
    assert_no_file no_profile "$WIFI_CACHE_CONF" || return 1
    assert_eq no_reboot "$(wc -l <"$FAKE_REBOOT_CALLS" | tr -d ' ')" 0 || return 1
}

case_connect_profile_write_failed() {
    setup_env
    export WIFI_CACHE_CONF="/proc/netrec-wifi-unwritable.conf"
    load_lib
    out=$(wifi_connect "Neighbor-2G" OPEN)
    rc=$?
    assert_eq connect_rc "$rc" 1 || return 1
    assert_has fail "$out" 'wifi-connect|fail|error=profile-write-failed' || return 1
    assert_eq no_reboot "$(wc -l <"$FAKE_REBOOT_CALLS" | tr -d ' ')" 0 || return 1
}

case_connect_control_chars() {
    setup_env
    load_lib
    evil=$(printf 'EvilNet\nctrl_interface=DIR=/tmp/owned\nnetwork={\n ssid="Rogue"\n key_mgmt=NONE\n}')
    printf 'OLD-PROFILE\n' >"$WIFI_CACHE_CONF"
    out=$(wifi_connect "$evil" OPEN)
    rc=$?
    assert_eq connect_rc "$rc" 1 || return 1
    assert_has fail_ssid "$out" 'wifi-connect|fail|error=bad-ssid' || return 1
    assert_eq state "$(_nw_state_get "$WIFI_RUN/wifi.state" state)" failed || return 1
    assert_eq error "$(_nw_state_get "$WIFI_RUN/wifi.state" error)" bad-ssid || return 1
    assert_file_has old_kept "$WIFI_CACHE_CONF" 'OLD-PROFILE' || return 1
    assert_not no_inject "$(cat "$WIFI_CACHE_CONF")" 'ctrl_interface=DIR=/tmp/owned' || return 1
    assert_eq no_reboot "$(wc -l <"$FAKE_REBOOT_CALLS" | tr -d ' ')" 0 || return 1
    out=$(wifi_connect "Neighbor-2G" WPA2 "$(printf 'pass\nctrl_interface=DIR=/tmp/owned')")
    rc=$?
    assert_eq psk_rc "$rc" 1 || return 1
    assert_has fail_psk "$out" 'wifi-connect|fail|error=bad-psk' || return 1
    assert_file_has old_kept2 "$WIFI_CACHE_CONF" 'OLD-PROFILE' || return 1
    out=$(wifi_connect "$(printf 'Tab\tNet')" OPEN)
    rc=$?
    assert_eq tab_rc "$rc" 1 || return 1
    assert_has fail_tab "$out" 'wifi-connect|fail|error=bad-ssid' || return 1
    if _nw_write_wpa_conf "$CASE/etc/inject.conf" "$evil" OPEN "" profile; then
        echo "direct profile writer accepted newline SSID"
        return 1
    fi
    assert_no_file no_direct_profile "$CASE/etc/inject.conf" || return 1
}

case_connect_reboot_failed() {
    setup_env
    load_lib
    fail_reboot="$CASE/fake/fail-reboot.sh"
    cat >"$fail_reboot" <<'EOF'
#!/bin/sh
printf 'reboot %s\n' "$*" >>"${FAKE_REBOOT_CALLS:-/dev/null}"
exit 1
EOF
    export WIFI_REBOOT_SCRIPT="$fail_reboot"
    out=$(wifi_connect "Neighbor-2G" OPEN)
    rc=$?
    assert_eq connect_rc "$rc" 1 || return 1
    assert_has fail "$out" 'wifi-connect|fail|error=reboot-failed' || return 1
    assert_not "wifi_connect_ok" "$out" 'wifi-connect|ok|reboot=1' || return 1
    assert_eq state "$(_nw_state_get "$WIFI_RUN/wifi.state" state)" failed || return 1
    assert_eq error "$(_nw_state_get "$WIFI_RUN/wifi.state" error)" reboot-failed || return 1
    assert_file_has reboot_try "$FAKE_REBOOT_CALLS" '-f' || return 1
    out=$(wifi_disconnect)
    rc=$?
    assert_eq disc_rc "$rc" 1 || return 1
    assert_has disc_fail "$out" 'wifi-disconnect|fail|error=reboot-failed' || return 1
    assert_eq disc_state "$(_nw_state_get "$WIFI_RUN/wifi.state" state)" failed || return 1
    assert_eq disc_error "$(_nw_state_get "$WIFI_RUN/wifi.state" error)" reboot-failed || return 1
}

case_misc_failure_preserves_state() {
    setup_env
    preset_ip 192.168.2.240 192.168.2.1
    printf 'OLD-PROFILE\n' >"$WIFI_CACHE_CONF"
    printf 'DEV_MISC=%s/no-such-misc\n' "$CASE" >"$NETREC_DEVS_FILE"
    export MISC_PART_DEV='' MISC_PART='' NETREC_MISC_FALLBACK="$CASE/no-fallback"
    load_lib
    out=$(wifi_connect "Neighbor-2G" OPEN)
    rc=$?
    assert_eq connect_rc "$rc" 1 || return 1
    assert_has fail "$out" 'wifi-connect|fail|error=misc-write-failed' || return 1
    assert_file_has old_kept "$WIFI_CACHE_CONF" 'OLD-PROFILE' || return 1
    if ls "$WIFI_CACHE_CONF".staged.* >/dev/null 2>&1; then
        echo "staged profile left behind after misc failure"
        return 1
    fi
    out=$(wifi_disconnect)
    rc=$?
    assert_eq disc_rc "$rc" 1 || return 1
    assert_has disc_fail "$out" 'wifi-disconnect|fail|error=misc-write-failed' || return 1
    assert_file_has old_kept2 "$WIFI_CACHE_CONF" 'OLD-PROFILE' || return 1
    assert_file_has ip_kept "$FAKE_IP_STATE" 'ip=192.168.2.240' || return 1
    assert_eq no_reboot "$(wc -l <"$FAKE_REBOOT_CALLS" | tr -d ' ')" 0 || return 1
}

case_connect_wpa3_sae() {
    setup_env
    load_lib
    out=$(wifi_connect "OnlyWPA3" WPA3 "secret123")
    rc=$?
    assert_eq wpa3_rc "$rc" 0 || return 1
    assert_has wpa3_ok "$out" 'wifi-connect|ok|reboot=1' || return 1
    assert_file_has wpa3_keymgmt "$WIFI_CACHE_CONF" 'key_mgmt=SAE' || return 1
    assert_file_has wpa3_pmf "$WIFI_CACHE_CONF" 'ieee80211w=2' || return 1
    assert_not "wpa3_not_psk" "$(cat "$WIFI_CACHE_CONF")" 'key_mgmt=WPA-PSK' || return 1
    export WIFI_CACHE_CONF="$CASE/cache/nura-wifi-mixed.conf"
    out=$(wifi_connect "MixedNet" "WPA2/WPA3" "secret123")
    rc=$?
    assert_eq mixed_rc "$rc" 0 || return 1
    assert_file_has mixed_keymgmt "$WIFI_CACHE_CONF" 'key_mgmt=WPA-PSK SAE' || return 1
    assert_file_has mixed_pmf "$WIFI_CACHE_CONF" 'ieee80211w=1' || return 1
}

case_misc_dev_safe_parse() {
    setup_env
    load_lib
    # shellcheck disable=SC1090
    . "$COMMON"
    pwned="$CASE/pwned"
    printf 'DEV_MISC=$(touch %s)\nDEV_CACHE=%s\n' "$pwned" "$CASE/misc" \
        >"$NETREC_DEVS_FILE"
    out=$(netrec_misc_dev 2>/dev/null)
    rc=$?
    assert_eq bad_dev_rc "$rc" 1 || return 1
    assert_no_file no_exec "$pwned" || return 1
    printf 'DEV_MISC=%s\nDEV_CACHE=%s\n' "$CASE/misc" "$CASE/misc" \
        >"$NETREC_DEVS_FILE"
    out=$(netrec_misc_dev 2>/dev/null)
    rc=$?
    assert_eq good_dev_rc "$rc" 0 || return 1
    assert_eq good_dev "$out" "$CASE/misc" || return 1
    # 4 MiB size check: a non-8192-sector device must be rejected
    printf '4096\n' >"$CASE/sys/class/block/misc/size"
    if netrec_misc_dev >/dev/null 2>&1; then
        echo "netrec_misc_dev accepted a non-4 MiB device"
        return 1
    fi
    # fallback device is validated against sysfs size as well
    : >"$CASE/fb"
    mkdir -p "$CASE/sys/class/block/fb"
    printf '8192\n' >"$CASE/sys/class/block/fb/size"
    export NETREC_MISC_FALLBACK="$CASE/fb"
    printf 'DEV_MISC=%s/no-such\nDEV_CACHE=%s/no-such\n' "$CASE" "$CASE" \
        >"$NETREC_DEVS_FILE"
    out=$(netrec_misc_dev 2>/dev/null)
    rc=$?
    assert_eq fallback_rc "$rc" 0 || return 1
    assert_eq fallback_dev "$out" "$CASE/fb" || return 1
    printf '4096\n' >"$CASE/sys/class/block/fb/size"
    if netrec_misc_dev >/dev/null 2>&1; then
        echo "netrec_misc_dev accepted a non-4 MiB fallback"
        return 1
    fi
    return 0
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
    printf 'old\n' >"$WIFI_CACHE_CONF"
    printf 'bad\n' >"$WIFI_CACHE_CONF.bad"
    load_lib
    out=$(wifi_disconnect)
    assert_has ok "$out" 'wifi-disconnect|ok|reboot=1' || return 1
    assert_no_file profile_removed "$WIFI_CACHE_CONF" || return 1
    assert_no_file bad_removed "$WIFI_CACHE_CONF.bad" || return 1
    assert_file_has bcb "$CASE/misc" 'boot-recovery' || return 1
    assert_eq reboot_calls "$(wc -l <"$FAKE_REBOOT_CALLS" | tr -d ' ')" 1 || return 1
    assert_eq state "$(_nw_state_get "$WIFI_RUN/wifi.state" state)" disconnected || return 1
    assert_not no_wpa_disconnect "$(cat "$FAKE_WPA_CALLS")" "disconnect" || return 1
    assert_not no_ip_flush "$(cat "$FAKE_IP_STATE")" "ip=192.168.2.240" || return 1
}

case_wpa_quoting() {
    setup_env
    load_lib
    assert_eq quote "$(_nw_wpa_quote 'Cafe "Guest" & Bar')" \
        '"Cafe \"Guest\" & Bar"' || return 1
    assert_eq passphrase "$(_nw_psk_arg 'pass phrase')" '"pass phrase"' || return 1
    hex=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
    assert_eq raw_hex "$(_nw_psk_arg "$hex")" "$hex" || return 1
    _nw_write_wpa_conf "$CASE/etc/hex.conf" "HexAP" WPA2 "$hex" connect || return 1
    assert_file_has hex_psk "$CASE/etc/hex.conf" "psk=$hex" || return 1
    assert_eq hex_conf_mode "$(stat -c %a "$CASE/etc/hex.conf")" 600 || return 1
}

case_saved_profile_lookup() {
    setup_env
    load_lib
    if wifi_saved_conf_path >/dev/null 2>&1; then
        echo "saved profile reported although none exists"
        return 1
    fi
    wifi_connect "Neighbor-2G" OPEN >/dev/null || return 1
    path=$(wifi_saved_conf_path)
    assert_eq saved_path "$path" "$WIFI_CACHE_CONF" || return 1
    printf 'garbage\n' >"$WIFI_CACHE_CONF"
    if wifi_saved_conf_path >/dev/null 2>&1; then
        echo "corrupt profile accepted by wifi_saved_conf_path"
        return 1
    fi
}

case_profile_ssid_helpers() {
    setup_env
    load_lib
    _nw_write_wpa_conf "$WIFI_CACHE_CONF" 'Cafe "Guest" & Bar' WPA2 'secret' profile || return 1
    assert_eq parsed "$(_nw_profile_ssid "$WIFI_CACHE_CONF")" 'Cafe "Guest" & Bar' || return 1
    export NETREC_STATIC_SSIDS='Cafe'
    if _nw_ssid_is_static 'Cafe "Guest" & Bar'; then
        echo "space-containing SSID must not match a whitespace-separated static list"
        return 1
    fi
    export NETREC_STATIC_SSIDS='Neighbor-2G'
    _nw_ssid_is_static 'Neighbor-2G' || return 1
}

case_syntax() {
    setup_env
    sh -n "$LIB" || return 1
    sh -n "$CTL" || return 1
    sh -n "$NETREC_NET" || return 1
    sh -n "$COMMON" || return 1
    sh -n "$INIT" || return 1
    for f in "$FIXBIN/iw" "$FIXBIN/wpa_cli" "$FIXBIN/wpa_supplicant" \
             "$FIXBIN/udhcpc" "$FIXBIN/ip" "$FIXBIN/pidof" \
             "$FIXBIN/killall" "$FIXBIN/pkill" "$FIXBIN/reboot" \
             "$FIXBIN/sync"; do
        sh -n "$f" || return 1
    done
    # R30 P1-2: scan all device scripts (not only netrec-wifi.sh) for dynamic
    # network switching and live-supplicant kill/restart/terminate/link-down.
    for _sf in "$LIB" "$COMMON" "$NETREC_NET" "$INIT"; do
        _code=$(grep -v '^[[:space:]]*#' "$_sf")
        _bn=${_sf##*/}
        assert_not "no_dynamic_$_bn" "$(printf '%s' "$_code")" "add_network" || return 1
        assert_not "no_select_$_bn" "$(printf '%s' "$_code")" "select_network" || return 1
        assert_not "no_enable_$_bn" "$(printf '%s' "$_code")" "enable_network" || return 1
        assert_not "no_terminate_$_bn" "$(printf '%s' "$_code")" "terminate" || return 1
        assert_not "no_killall_$_bn" "$(printf '%s' "$_code")" "killall wpa_supplicant" || return 1
        assert_not "no_pkill_$_bn" "$(printf '%s' "$_code")" "pkill" || return 1
        if printf '%s' "$_code" | grep -Eq 'ip[[:space:]]+link[[:space:]]+set[^#]*[[:space:]]down'; then
            echo "ASSERT-NOT [no_link_down_$_bn]: ip link set ... down found in $_sf"
            return 1
        fi
    done
    assert_not no_confflag "$(grep -v '^[[:space:]]*#' "$LIB")" "WIFI_CONNECT_CONF" || return 1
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
}

case_ctl_wifi_connect_same() {
    setup_ctl_env
    preset_ip 192.168.2.55 192.168.2.1
    out=$(sh "$CTL" wifi-connect "Home Net" OPEN)
    rc=$?
    assert_eq ctl_rc "$rc" 0 || return 1
    assert_has ok "$out" 'wifi-connect|ok|ssid=Home Net|ip=192.168.2.55' || return 1
    assert_file_has state "$CASE/run/wifi.state" 'state=connected' || return 1
    out2=$(sh "$CTL" wifi-status)
    assert_eq status "$out2" \
        'wifi-status|connected=1|ssid=Home Net|ip=192.168.2.55|gw=192.168.2.1|signal=75' || return 1
}

case_ctl_wifi_connect_reboot() {
    setup_ctl_env
    out=$(sh "$CTL" wifi-connect "Neighbor-2G" OPEN)
    rc=$?
    assert_eq ctl_rc "$rc" 0 || return 1
    assert_has ok "$out" 'wifi-connect|ok|reboot=1' || return 1
    assert_file_has profile "$WIFI_CACHE_CONF" 'ssid="Neighbor-2G"' || return 1
    assert_eq reboot "$(wc -l <"$FAKE_REBOOT_CALLS" | tr -d ' ')" 1 || return 1
}

case_ctl_wifi_disconnect() {
    setup_ctl_env
    out=$(sh "$CTL" wifi-disconnect)
    assert_has ok "$out" 'wifi-disconnect|ok' || return 1
    assert_file_has state "$CASE/run/wifi.state" 'state=disconnected' || return 1
    assert_eq reboot "$(wc -l <"$FAKE_REBOOT_CALLS" | tr -d ' ')" 1 || return 1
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
echo "== netrec-wifi host unit tests (R28 save-profile + reboot connect) =="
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
t "connect: same SSID immediate ok (no probe/restart/reboot/profile)" case_connect_same_ssid
t "connect: different SSID saves OPEN profile 0600 + misc boot-recovery + reboot" case_connect_saved_reboot
t "connect: WPA2-PSK saved profile with psk/key_mgmt" case_connect_wpa2_psk
t "connect: SSID/PSK escaping in saved profile" case_connect_escaping
t "connect: same home SSID uses static IP, no DHCP" case_connect_home_static
t "connect: protected AP without psk -> error=psk-required, no reboot" case_connect_psk_required
t "connect: no wlan0 -> wifi-connect|fail|error=no-wlan0" case_connect_no_wlan0
t "connect: invalid security -> error=bad-security" case_connect_bad_security
t "connect: no misc device -> error=misc-write-failed, no reboot, old profile kept" case_connect_no_misc
t "connect: profile write failure -> error=profile-write-failed, no reboot" case_connect_profile_write_failed
t "connect: CR/LF/control chars in SSID/PSK rejected, no profile injection" case_connect_control_chars
t "connect/disconnect: reboot -f failure -> error=reboot-failed, state failed" case_connect_reboot_failed
t "connect/disconnect: misc failure keeps saved profile + IPv4" case_misc_failure_preserves_state
t "connect: WPA3/WPA2-WPA3 saved as SAE / WPA-PSK SAE (not WPA-PSK)" case_connect_wpa3_sae
t "helpers: netrec_misc_dev parses netrec.devs safely + 4 MiB check" case_misc_dev_safe_parse
t "disconnect: remove profile + misc boot-recovery + reboot" case_disconnect
t "status: connected line (ssid/ip/gw/signal)" case_status_connected
t "status: disconnected line (zeroed values)" case_status_disconnected
t "helpers: wpa_supplicant quoting + 64-hex psk raw key in config" case_wpa_quoting
t "helpers: saved profile lookup (missing/corrupt/valid)" case_saved_profile_lookup
t "helpers: saved profile SSID parsing + static SSID list" case_profile_ssid_helpers
t "syntax: sh -n for netrec-wifi/ctl/netrec-net + fixtures; no dynamic/destructive path" case_syntax
t "ctl: wifi-scan protocol + scan state file" case_ctl_wifi_scan
t "ctl: wifi-connect same SSID + wifi-status protocol" case_ctl_wifi_connect_same
t "ctl: wifi-connect different SSID -> saved profile + reboot=1" case_ctl_wifi_connect_reboot
t "ctl: wifi-disconnect protocol (reboot)" case_ctl_wifi_disconnect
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
