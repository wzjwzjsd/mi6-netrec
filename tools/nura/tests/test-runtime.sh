#!/bin/sh
# test-runtime.sh — host-side unit tests for the R23/R27/R28 runtime fixes:
#
#   R27  real online check: wlan0 associated + usable IPv4 + sshd; a bare or
#        stale IPv4 never counts as online; watchdog accepts ONLINE marker OR
#        that triple.
#   R28  /init supervision: stale-IP flush; at 60s a NON-DESTRUCTIVE retry
#        (keep a live supplicant, reassociate; start once if absent); at 180s
#        clear misc BCB + reboot -f into Android.
#   R28  Wi-Fi connect = save profile + misc boot-recovery + reboot; no runtime
#        supplicant kill/restart.  Boot path associates once from saved
#        profile; home SSIDs use static IP; bad profiles are quarantined.
#
# All host-only: fixtures/runtime-bin + fixtures/bin are first in PATH; no
# root, no real interface, no device, no /etc or /run writes.
#
#   tools/nura/tests/test-runtime.sh
set -u

TESTS_DIR=$(cd "$(dirname "$0")" && pwd)
NURA_DIR=$(cd "$TESTS_DIR/.." && pwd)
RTBIN="$TESTS_DIR/fixtures/runtime-bin"
FIXBIN="$TESTS_DIR/fixtures/bin"
CTL="$NURA_DIR/gui-netrec-ctl.sh"
NETREC_NET="$NURA_DIR/netrec-net.sh"
WATCHDOG="$NURA_DIR/netrec-watchdog.sh"
INIT="$NURA_DIR/init"
COMMON="$NURA_DIR/netrec-common.sh"
BASEPATH=$PATH
REAL_SLEEP=$(PATH="$BASEPATH" command -v sleep 2>/dev/null || echo /bin/sleep)

TMPBASE=$(mktemp -d "${TMPDIR:-/tmp}/netrec-runtime-test.XXXXXX") || {
    echo "cannot create a temp dir under ${TMPDIR:-/tmp}" >&2
    exit 2
}
trap '[ -n "${NETREC_TEST_KEEP:-}" ] || rm -rf "$TMPBASE"' EXIT INT TERM HUP

PASS=0
FAIL=0
FAILED=""
CASE=""

ok() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$1"; }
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
    printf 'ASSERT-HAS  [%s]: needle [%s] not found; output was:\n-----8<-----\n%s\n-----8<-----\n' \
        "$1" "$3" "$2"
    return 1
}
assert_not_has() { # label haystack needle
    case "$2" in
        *"$3"*) ;;
        *) return 0 ;;
    esac
    printf 'ASSERT-NOT  [%s]: unexpected [%s] in:\n%s\n' "$1" "$3" "$2"
    return 1
}
assert_file() { # label path
    [ -e "$2" ] && return 0
    printf 'ASSERT-FILE [%s] missing: %s\n' "$1" "$2"
    return 1
}
assert_no_file() { # label path
    [ ! -e "$2" ] && return 0
    printf 'ASSERT-FILE [%s] unexpected: %s\n' "$1" "$2"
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
rt_case_env() { # $1 = case dir, $2 = NETREC_TIMEOUT (default 240)
    CASE=$1
    _rto=${2:-240}
    rm -rf "$CASE"
    mkdir -p "$CASE/run" "$CASE/etc" "$CASE/wpa" "$CASE/cache" "$CASE/fake" \
        "$CASE/sys/class/net/wlan0" "$CASE/sys/class/block/misc"
    for _f in netrec-common.sh netrec-devs.sh netrec-fw.sh netrec-net.sh \
              netrec-wifi.sh netrec-ssh.sh; do
        ln -sf "$NURA_DIR/$_f" "$CASE/etc/$_f"
    done
    cat >"$CASE/etc/netrec.conf" <<EOF
NETREC_TIMEOUT=$_rto
NETREC_SSID_PRIMARY="MyRouter-2.4G"
NETREC_SSID_SECONDARY="MyRouter-5G"
NETREC_IFACE=wlan0
NETREC_IP=192.168.2.240
NETREC_PREFIX=24
NETREC_GW=192.168.2.1
NETREC_DNS=192.168.2.1
NETREC_SSH_PORTS="22 2222"
NETREC_FW_DIR=$CASE/no-fw
NETREC_CACHE_FALLBACK=$CASE/no-cache-dev
NETREC_MISC_FALLBACK=$CASE/no-misc
NETREC_MODEM_FALLBACK=$CASE/no-modem
NETREC_STATIC_SSIDS="MyRouter-2.4G MyRouter-5G HomeNet"
EOF
    cat >"$CASE/etc/wpa_supplicant.conf" <<EOF
ctrl_interface=DIR=$CASE/wpa
update_config=0
ap_scan=1

network={
    ssid="MyRouter-2.4G"
    key_mgmt=NONE
    priority=2
}
EOF
    : >"$CASE/misc"
    printf '8192\n' >"$CASE/sys/class/block/misc/size"
    printf 'DEV_CACHE=%s\nDEV_MISC=%s\nDEV_MODEM=\n' "$CASE/misc" "$CASE/misc" \
        >"$CASE/run/netrec.devs"
    : >"$CASE/fake/ip"
    : >"$CASE/fake/calls.log"
    : >"$CASE/fake/udhcpc.calls"
    : >"$CASE/fake/kill.calls"
    : >"$CASE/fake/reboot-wifi.calls"

    _rtpath="$RTBIN:$FIXBIN:$BASEPATH"
    export CASE NETREC_ETC="$CASE/etc" NETREC_RUN="$CASE/run" \
        NETREC_CONSOLE=/dev/null NETREC_ONLINE="$CASE/run/netrec.online" NETREC_PATH="$_rtpath" \
        NETREC_LOG="$CASE/run/nura-netrec.log" NETREC_LOGFILE="nura-netrec.log" \
        NETREC_DLOG="$CASE/run/nura-dmesg.log" \
        NETREC_DEVS_FILE="$CASE/run/netrec.devs" \
        NETREC_SYS_BLOCK="$CASE/sys/class/block" \
        NETREC_RESOLV_CONF="$CASE/resolv.conf" WIFI_RESOLV_CONF="$CASE/resolv.conf" \
        WIFI_CACHE_CONF="$CASE/cache/nura-wifi.conf" WIFI_RUN="$CASE/run" \
        WIFI_BOOT_RUN="$CASE/run" \
        WIFI_IFACE=wlan0 WIFI_SYSFS_ROOT="$CASE/sys" WPA_CTRL_DIR="$CASE/wpa" \
        WPA_SUPPLICANT_BIN=wpa_supplicant WIFI_LOG="$CASE/wifi.log" \
        WIFI_SAVE_CONFIG=1 WIFI_ASSOC_TIMEOUT=1 WIFI_POLL_INTERVAL=0.02 \
        WIFI_RESTORE_PREV_TIMEOUT=2 WIFI_RESTORE_BOOT_TIMEOUT=2 \
        WIFI_RESTORE_TRIES=2 \
        WIFI_SCAN_WAIT=1 WIFI_SCAN_BUDGET=2 WIFI_IW_SCAN_TIMEOUT=1 \
        WIFI_DHCP_TRIES=1 WIFI_DHCP_PAUSE=0 \
        WIFI_BOOT_CONF="$CASE/etc/wpa_supplicant.conf" \
        WIFI_NET_SCRIPT="$CASE/etc/netrec-net.sh" \
        WIFI_REBOOT_SCRIPT="$FIXBIN/reboot-wifi.sh" \
        NETREC_CONF="$CASE/etc/netrec.conf" \
        FAKE_IP_STATE="$CASE/fake/ip" \
        FAKE_UDHCPC_CALLS="$CASE/fake/udhcpc.calls" FAKE_UDHCPC_MODE=ok \
        FAKE_KILL_CALLS="$CASE/fake/kill.calls" \
        FAKE_REBOOT_CALLS="$CASE/fake/reboot-wifi.calls" \
        RT_CALLS="$CASE/fake/calls.log" RT_STATE="$CASE/fake" \
        FAKE_GOOD_SSIDS="MyRouter-2.4G MyRouter-5G HomeNet GoodNet" \
        FAKE_SSH_LISTEN=0 FAKE_WPA_PING=auto \
        FAKE_WPA_STRICT_SOCKET=1 \
        FAKE_KILL_STUBBORN=0 \
        NETREC_WIFI_LIB="$NURA_DIR/netrec-wifi.sh" FAKE_REAL_SLEEP="$REAL_SLEEP"
    PATH="$_rtpath"
    export PATH
}

write_saved_profile() { # $1 ssid  $2 psk
    mkdir -p "${WIFI_CACHE_CONF%/*}"
    cat >"$WIFI_CACHE_CONF" <<EOF
# /cache/nura-wifi.conf — fixture saved profile
ctrl_interface=DIR=$CASE/wpa
update_config=0
ap_scan=1

network={
    ssid="$1"
    psk="$2"
    key_mgmt=WPA-PSK
    priority=5
}
EOF
}

rt_set_assoc() { # $1 ssid (default GoodNet)
    _ra_ssid=${1:-GoodNet}
    cat >"$CASE/fake/good.conf" <<EOF
ctrl_interface=DIR=$CASE/wpa
network={
    ssid="$_ra_ssid"
    key_mgmt=NONE
}
EOF
    printf '%s\n' "$CASE/fake/good.conf" >"$RT_STATE/wpa.conf"
    : >"$RT_STATE/wpa.running"
    : >"$CASE/wpa/wlan0"
}

wait_log() { # $1 file $2 needle [$3 loops]
    _wl_i=0
    _wl_n=${3:-80}
    while [ "$_wl_i" -lt "$_wl_n" ]; do
        grep -qF -- "$2" "$1" 2>/dev/null && return 0
        "$REAL_SLEEP" 0.1
        _wl_i=$((_wl_i + 1))
    done
    return 1
}

# ===========================================================================
# watchdog / online predicate (R27, unchanged semantics)
# ===========================================================================
case_wd_marker() {
    rt_case_env "$CASE" 2 || return 1
    printf '1\n' >"$NETREC_ONLINE"
    timeout 10 sh "$WATCHDOG" >"$CASE/wd.out" 2>"$CASE/wd.err"
    _rc=$?
    assert_eq watchdog_rc "$_rc" 0 || return 1
    assert_file_has disarmed "$NETREC_LOG" "online confirmed" || return 1
    assert_not_has no_fallback "$(cat "$NETREC_LOG" 2>/dev/null)" "FALLBACK TO ANDROID" || return 1
    assert_no_file reboot "$RT_STATE/reboot.log" || return 1
}

case_wd_assoc_ip_ssh() {
    rt_case_env "$CASE" 2 || return 1
    rm -f "$NETREC_ONLINE"
    printf 'ip=192.168.2.55\ngw=192.168.2.1\n' >"$FAKE_IP_STATE"
    export FAKE_SSH_LISTEN=1
    rt_set_assoc GoodNet
    timeout 10 sh "$WATCHDOG" >"$CASE/wd.out" 2>"$CASE/wd.err"
    _rc=$?
    assert_eq watchdog_rc "$_rc" 0 || return 1
    assert_file_has disarmed "$NETREC_LOG" "online confirmed" || return 1
    assert_no_file reboot "$RT_STATE/reboot.log" || return 1
}

case_wd_ip_ssh_no_assoc() {
    rt_case_env "$CASE" 2 || return 1
    rm -f "$NETREC_ONLINE"
    printf 'ip=192.168.2.55\ngw=192.168.2.1\n' >"$FAKE_IP_STATE"
    export FAKE_SSH_LISTEN=1
    timeout 10 sh "$WATCHDOG" >"$CASE/wd.out" 2>"$CASE/wd.err" || true
    assert_file_has fallback "$NETREC_LOG" "FALLBACK TO ANDROID" || return 1
    assert_file_has reboot "$RT_STATE/reboot.log" "reboot -f" || return 1
    assert_not_has no_disarm "$(cat "$NETREC_LOG" 2>/dev/null)" "online confirmed" || return 1
}

case_wd_ip_only() {
    rt_case_env "$CASE" 2 || return 1
    rm -f "$NETREC_ONLINE"
    printf 'ip=192.168.2.55\ngw=192.168.2.1\n' >"$FAKE_IP_STATE"
    export FAKE_SSH_LISTEN=0
    timeout 10 sh "$WATCHDOG" >"$CASE/wd.out" 2>"$CASE/wd.err" || true
    assert_file_has fallback "$NETREC_LOG" "FALLBACK TO ANDROID" || return 1
    assert_file_has reboot "$RT_STATE/reboot.log" "reboot -f" || return 1
    assert_not_has no_disarm "$(cat "$NETREC_LOG" 2>/dev/null)" "online confirmed" || return 1
}

case_wd_assoc_ip_no_ssh() {
    rt_case_env "$CASE" 2 || return 1
    rm -f "$NETREC_ONLINE"
    printf 'ip=192.168.2.55\ngw=192.168.2.1\n' >"$FAKE_IP_STATE"
    export FAKE_SSH_LISTEN=0
    rt_set_assoc GoodNet
    timeout 10 sh "$WATCHDOG" >"$CASE/wd.out" 2>"$CASE/wd.err" || true
    assert_file_has fallback "$NETREC_LOG" "FALLBACK TO ANDROID" || return 1
    assert_file_has reboot "$RT_STATE/reboot.log" "reboot -f" || return 1
}

case_wd_ssh_only() {
    rt_case_env "$CASE" 2 || return 1
    rm -f "$NETREC_ONLINE"
    export FAKE_SSH_LISTEN=1
    timeout 10 sh "$WATCHDOG" >"$CASE/wd.out" 2>"$CASE/wd.err" || true
    assert_file_has fallback "$NETREC_LOG" "FALLBACK TO ANDROID" || return 1
    assert_file_has reboot "$RT_STATE/reboot.log" "reboot -f" || return 1
}

case_wd_offline() {
    rt_case_env "$CASE" 2 || return 1
    rm -f "$NETREC_ONLINE"
    timeout 10 sh "$WATCHDOG" >"$CASE/wd.out" 2>"$CASE/wd.err" || true
    assert_file_has fallback "$NETREC_LOG" "FALLBACK TO ANDROID" || return 1
    assert_file_has reboot "$RT_STATE/reboot.log" "reboot -f" || return 1
}

# ===========================================================================
# R28 supervision
# ===========================================================================
case_supervision_stale_flush() {
    rt_case_env "$CASE" || return 1
    rm -f "$NETREC_ONLINE"
    printf 'ip=192.168.2.55\ngw=192.168.2.1\n' >"$FAKE_IP_STATE"
    export FAKE_SSH_LISTEN=1
    timeout 10 sh -c '. "$NETREC_ETC/netrec-common.sh"
        NETREC_SUPERVISE_LOST=0; NETREC_SUPERVISE_RETRIED=0
        netrec_supervision_tick' >"$CASE/tick.out" 2>"$CASE/tick.err" || true
    assert_file_has flush "$NETREC_LOG" "stale IPv4 192.168.2.55/24 -> flush" || return 1
    assert_eq flushed "$(cat "$FAKE_IP_STATE")" "ip=
gw=" || return 1
    assert_not_has no_retry "$(cat "$NETREC_LOG")" "retrying default Wi-Fi" || return 1
}

case_supervision_live_retry() {
    rt_case_env "$CASE" || return 1
    rm -f "$NETREC_ONLINE"
    rt_set_assoc GoodNet
    export FAKE_SSH_LISTEN=0
    timeout 15 sh -c '. "$NETREC_ETC/netrec-common.sh"
        NETREC_SUPERVISE_LOST=0; NETREC_SUPERVISE_RETRIED=0
        netrec_supervision_tick; netrec_supervision_tick' \
        >"$CASE/tick.out" 2>"$CASE/tick.err" || true
    assert_file_has retry "$NETREC_LOG" "60s >= 60s -> retrying default Wi-Fi config (non-destructive)" || return 1
    assert_file_has kept "$NETREC_LOG" "supplicant alive -> reassociate only (no network switch)" || return 1
    assert_not_has no_enable "$(cat "$RT_CALLS")" "cmd=enable_network" || return 1
    assert_not_has no_select "$(cat "$RT_CALLS")" "cmd=select_network" || return 1
    assert_not_has no_add "$(cat "$RT_CALLS")" "cmd=add_network" || return 1
    assert_file_has reassoc "$RT_CALLS" "cmd=reassociate" || return 1
    assert_not_has no_kill "$(cat "$RT_CALLS")" "killall wpa_supplicant" || return 1
    assert_not_has no_term "$(cat "$RT_CALLS")" "cmd=terminate" || return 1
    assert_not_has no_start "$(cat "$RT_CALLS")" "wpa_supplicant -B" || return 1
    assert_file_has static "$FAKE_IP_STATE" "ip=192.168.2.240" || return 1
    assert_file_has log "$NETREC_LOG" "live supplicant reassociated" || return 1
}

case_supervision_absent_retry() {
    rt_case_env "$CASE" || return 1
    rm -f "$NETREC_ONLINE" "$CASE/wpa/wlan0" "$RT_STATE/wpa.running"
    export FAKE_SSH_LISTEN=0
    timeout 15 sh -c '. "$NETREC_ETC/netrec-common.sh"
        NETREC_SUPERVISE_LOST=0; NETREC_SUPERVISE_RETRIED=0
        netrec_supervision_tick; netrec_supervision_tick' \
        >"$CASE/tick.out" 2>"$CASE/tick.err" || true
    assert_file_has retry "$NETREC_LOG" "supplicant absent -> start once with default config" || return 1
    assert_file_has started "$RT_CALLS" "wpa_supplicant -B -Dnl80211 -i wlan0 -c $CASE/etc/wpa_supplicant.conf" || return 1
    assert_not_has no_kill "$(cat "$RT_CALLS")" "killall wpa_supplicant" || return 1
    assert_file_has static "$FAKE_IP_STATE" "ip=192.168.2.240" || return 1
    assert_file_has assoc "$NETREC_LOG" "default Wi-Fi started once and associated" || return 1
}

case_supervision_180s_fallback() {
    rt_case_env "$CASE" || return 1
    rm -f "$NETREC_ONLINE"
    export FAKE_GOOD_SSIDS="HomeNet GoodNet" FAKE_SSH_LISTEN=0
    timeout 15 sh -c '. "$NETREC_ETC/netrec-common.sh"
        NETREC_SUPERVISE_LOST=0; NETREC_SUPERVISE_RETRIED=0
        while :; do netrec_supervision_tick || break; done' \
        >"$CASE/tick.out" 2>"$CASE/tick.err" || true
    assert_file_has retry_once "$NETREC_LOG" "60s >= 60s -> retrying default Wi-Fi config" || return 1
    assert_eq retry_count "$(grep -c 'retrying default Wi-Fi config' "$NETREC_LOG" 2>/dev/null)" 1 || return 1
    assert_file_has retry_failed "$NETREC_LOG" "default Wi-Fi retry returned 1" || return 1
    assert_file_has fallback_log "$NETREC_LOG" "180s >= 180s -> fallback to Android" || return 1
    assert_file_has reboot "$RT_STATE/reboot.log" "reboot -f" || return 1
    assert_no_file no_marker "$NETREC_ONLINE" || return 1
}

case_boot_stale_socket_cleanup() {
    rt_case_env "$CASE" || return 1
    rm -f "$NETREC_ONLINE" "$RT_STATE/wpa.running"
    : >"$CASE/wpa/wlan0"
    sh "$NETREC_NET" wifi default >"$CASE/net.out" 2>"$CASE/net.err"
    _rc=$?
    assert_eq net_rc "$_rc" 0 || { sed 's/^/      /' "$CASE/net.err" | tail -n 30; return 1; }
    assert_file_has socket_rm "$NETREC_LOG" "removed stale supplicant socket $CASE/wpa/wlan0" || return 1
    assert_file_has assoc "$NETREC_LOG" "wifi: associated after" || return 1
    assert_file_has static_ip "$NETREC_LOG" "wifi: IP 192.168.2.240/24 up" || return 1
    assert_file_has online_marker "$NETREC_ONLINE" '1' || return 1
    assert_not_has no_kill "$(cat "$RT_CALLS")" "killall wpa_supplicant" || return 1
}

# ===========================================================================
# R28 GUI/ctl connect via reboot
# ===========================================================================
case_gui_connect_same() {
    rt_case_env "$CASE" || return 1
    rt_set_assoc GoodNet
    printf 'ip=192.168.2.55\ngw=192.168.2.1\n' >"$FAKE_IP_STATE"
    export FAKE_SSH_LISTEN=0
    _out=$(sh "$CTL" wifi-connect "GoodNet" OPEN 2>"$CASE/ctl.err")
    _rc=$?
    assert_eq ctl_rc "$_rc" 0 || return 1
    assert_has ctl_ok "$_out" 'wifi-connect|ok|ssid=GoodNet|ip=192.168.2.55' || return 1
    assert_file_has state "$CASE/run/wifi.state" 'state=connected' || return 1
    assert_file_has marker "$NETREC_ONLINE" '1' || return 1
    assert_file_has marker_log "$WIFI_LOG" "same SSID" || return 1
    assert_not_has no_kill "$(cat "$RT_CALLS")" "killall wpa_supplicant" || return 1
    assert_not_has no_start "$(cat "$RT_CALLS")" "wpa_supplicant -B" || return 1
    assert_eq no_reboot "$(wc -l <"$FAKE_REBOOT_CALLS" | tr -d ' ')" 0 || return 1
    timeout 10 sh "$WATCHDOG" >"$CASE/wd.out" 2>"$CASE/wd.err"
    assert_eq watchdog_rc "$?" 0 || return 1
    assert_file_has wd_disarmed "$NETREC_LOG" "online confirmed" || return 1
    assert_no_file wd_reboot "$RT_STATE/reboot.log" || return 1
}

case_gui_connect_reboot() {
    rt_case_env "$CASE" || return 1
    _out=$(sh "$CTL" wifi-connect "NeighborNet" WPA2 "secret123" 2>"$CASE/ctl.err")
    _rc=$?
    assert_eq ctl_rc "$_rc" 0 || return 1
    assert_has ctl_ok "$_out" 'wifi-connect|ok|reboot=1' || return 1
    assert_file_has state "$CASE/run/wifi.state" 'state=connecting' || return 1
    assert_file_has profile_ssid "$WIFI_CACHE_CONF" 'ssid="NeighborNet"' || return 1
    assert_file_has profile_psk "$WIFI_CACHE_CONF" 'psk="secret123"' || return 1
    assert_eq profile_mode "$(stat -c %a "$WIFI_CACHE_CONF")" 600 || return 1
    assert_file_has bcb "$CASE/misc" 'boot-recovery' || return 1
    assert_file_has reboot "$FAKE_REBOOT_CALLS" 'reboot -f' || return 1
    assert_not_has no_kill "$(cat "$RT_CALLS")" "killall wpa_supplicant" || return 1
    assert_not_has no_start "$(cat "$RT_CALLS")" "wpa_supplicant -B" || return 1
    assert_no_file no_marker "$NETREC_ONLINE" || return 1
}

case_gui_connect_no_misc() {
    rt_case_env "$CASE" || return 1
    printf 'DEV_MISC=%s/no-misc\n' "$CASE" >"$NETREC_DEVS_FILE"
    export MISC_PART_DEV='' MISC_PART='' NETREC_MISC_FALLBACK="$CASE/no-fallback"
    _out=$(sh "$CTL" wifi-connect "NeighborNet" OPEN 2>"$CASE/ctl.err")
    _rc=$?
    assert_eq ctl_rc "$_rc" 1 || return 1
    assert_has ctl_fail "$_out" 'wifi-connect|fail|error=misc-write-failed' || return 1
    assert_no_file no_profile "$WIFI_CACHE_CONF" || return 1
    assert_eq no_reboot "$(wc -l <"$FAKE_REBOOT_CALLS" | tr -d ' ')" 0 || return 1
}

case_gui_disconnect() {
    rt_case_env "$CASE" || return 1
    write_saved_profile "HomeNet" "secret123"
    _out=$(sh "$CTL" wifi-disconnect 2>"$CASE/ctl.err")
    assert_has ok "$_out" 'wifi-disconnect|ok|reboot=1' || return 1
    assert_no_file profile_removed "$WIFI_CACHE_CONF" || return 1
    assert_file_has bcb "$CASE/misc" 'boot-recovery' || return 1
    assert_file_has reboot "$FAKE_REBOOT_CALLS" 'reboot -f' || return 1
    assert_file_has state "$CASE/run/wifi.state" 'state=disconnected' || return 1
}

# ===========================================================================
# boot-time saved profile
# ===========================================================================
case_saved_bad_fallback() {
    rt_case_env "$CASE" || return 1
    write_saved_profile "BadNet" "secret123"
    : >"$CASE/wpa/wlan0"
    sh "$NETREC_NET" wifi >"$CASE/net.out" 2>"$CASE/net.err"
    _rc=$?
    assert_eq net_rc "$_rc" 1 || { sed 's/^/      /' "$CASE/net.err" | tail -n 30; return 1; }
    assert_no_file saved_gone "$WIFI_CACHE_CONF" || return 1
    assert_file_has bad_renamed "$WIFI_CACHE_CONF.bad" "BadNet" || return 1
    assert_file_has fail_log "$NETREC_LOG" "saved profile FAILED to associate" || return 1
    assert_file_has quarantine "$NETREC_LOG" "quarantined bad saved profile" || return 1
    assert_file_has first_supp "$RT_CALLS" "wpa_supplicant -B -Dnl80211 -i wlan0 -c $WIFI_CACHE_CONF" || return 1
    # R30 P0-2: no terminate/restart and no second start in this boot
    assert_not_has no_second_supp "$(cat "$RT_CALLS")" "wpa_supplicant -B -Dnl80211 -i wlan0 -c $CASE/etc/wpa_supplicant.conf" || return 1
    assert_not_has no_term "$(cat "$RT_CALLS")" "cmd=terminate" || return 1
    assert_not_has no_kill "$(cat "$RT_CALLS")" "killall wpa_supplicant" || return 1
    assert_not_has no_pkill "$(cat "$RT_CALLS")" "pkill" || return 1
    assert_not_has no_term_log "$(cat "$NETREC_LOG")" "graceful terminate" || return 1
    # live supplicant ctrl socket is preserved
    assert_file socket_kept "$CASE/wpa/wlan0" || return 1
    assert_file_has bcb "$CASE/misc" "boot-recovery" || return 1
    assert_file_has reboot "$FAKE_REBOOT_CALLS" "reboot -f" || return 1
    assert_no_file no_online "$NETREC_ONLINE" || return 1
}

case_saved_bad_fallback_next_boot() {
    rt_case_env "$CASE" || return 1
    write_saved_profile "BadNet" "secret123"
    sh "$NETREC_NET" wifi >"$CASE/net1.out" 2>"$CASE/net1.err" || true
    assert_file_has bad_renamed "$WIFI_CACHE_CONF.bad" "BadNet" || return 1
    assert_no_file saved_gone "$WIFI_CACHE_CONF" || return 1
    # Simulate the next boot (fresh supplicant state): no saved profile ->
    # associate ONCE with the built-in default config.
    rm -f "$CASE/fake/wpa.running" "$CASE/fake/wpa.conf" "$CASE/fake/selected" \
        "$CASE/wpa/wlan0" "$NETREC_ONLINE"
    : >"$RT_CALLS"
    : >"$FAKE_REBOOT_CALLS"
    sh "$NETREC_NET" wifi >"$CASE/net2.out" 2>"$CASE/net2.err"
    _rc=$?
    assert_eq net_rc "$_rc" 0 || { sed 's/^/      /' "$CASE/net2.err" | tail -n 30; return 1; }
    assert_file_has default_supp "$RT_CALLS" "wpa_supplicant -B -Dnl80211 -i wlan0 -c $CASE/etc/wpa_supplicant.conf" || return 1
    assert_not_has no_saved_start "$(cat "$RT_CALLS")" "nura-wifi.conf" || return 1
    assert_not_has no_reboot2 "$(cat "$FAKE_REBOOT_CALLS")" "reboot" || return 1
    assert_file_has static_ip "$FAKE_IP_STATE" "ip=192.168.2.240" || return 1
    assert_file_has online_marker "$NETREC_ONLINE" '1' || return 1
}

case_saved_home_static() {
    rt_case_env "$CASE" || return 1
    write_saved_profile "MyRouter-5G" "secret123"
    sh "$NETREC_NET" wifi >"$CASE/net.out" 2>"$CASE/net.err"
    _rc=$?
    assert_eq net_rc "$_rc" 0 || { sed 's/^/      /' "$CASE/net.err" | tail -n 30; return 1; }
    assert_file saved_kept "$WIFI_CACHE_CONF" || return 1
    assert_no_file no_bad "$WIFI_CACHE_CONF.bad" || return 1
    assert_file_has static_log "$NETREC_LOG" "static IP 192.168.2.240/24 up for saved home SSID MyRouter-5G" || return 1
    assert_eq udhcpc_calls "$(wc -l <"$FAKE_UDHCPC_CALLS" | tr -d ' ')" 0 || return 1
    assert_file_has static_ip "$FAKE_IP_STATE" "ip=192.168.2.240" || return 1
    assert_file_has online_marker "$NETREC_ONLINE" '1' || return 1
}

case_saved_good_dhcp() {
    rt_case_env "$CASE" || return 1
    write_saved_profile "GoodNet" "secret123"
    sh "$NETREC_NET" wifi >"$CASE/net.out" 2>"$CASE/net.err"
    _rc=$?
    assert_eq net_rc "$_rc" 0 || { sed 's/^/      /' "$CASE/net.err" | tail -n 30; return 1; }
    assert_file saved_kept "$WIFI_CACHE_CONF" || return 1
    assert_no_file no_bad "$WIFI_CACHE_CONF.bad" || return 1
    assert_file_has dhcp_log "$NETREC_LOG" "DHCP ok, IP 192.168.2.55" || return 1
    assert_file_has online_marker "$NETREC_ONLINE" '1' || return 1
    assert_file_has saved_supp "$RT_CALLS" "wpa_supplicant -B -Dnl80211 -i wlan0 -c $WIFI_CACHE_CONF" || return 1
    assert_not_has no_fallback "$(cat "$NETREC_LOG")" "saved profile FAILED" || return 1
}

case_saved_both_fail() {
    rt_case_env "$CASE" 2 || return 1
    write_saved_profile "BadNet" "secret123"
    export FAKE_GOOD_SSIDS="HomeNet GoodNet" FAKE_SSH_LISTEN=0
    # Boot 1: bad saved profile -> quarantine + BCB + reboot (no restart)
    sh "$NETREC_NET" wifi >"$CASE/net.out" 2>"$CASE/net.err"
    _rc=$?
    assert_eq net_rc "$_rc" 1 || return 1
    assert_file_has bad_renamed "$WIFI_CACHE_CONF.bad" "BadNet" || return 1
    assert_file_has fail_saved "$NETREC_LOG" "saved profile FAILED to associate" || return 1
    assert_file_has bcb "$CASE/misc" "boot-recovery" || return 1
    assert_file_has reboot_wifi "$FAKE_REBOOT_CALLS" "reboot -f" || return 1
    assert_no_file no_marker "$NETREC_ONLINE" || return 1
    assert_not_has no_static_ip "$(cat "$FAKE_IP_STATE")" "192.168.2.240" || return 1
    # Boot 2: default config also fails -> normal 180 s Android fallback
    rm -f "$CASE/fake/wpa.running" "$CASE/fake/wpa.conf" "$CASE/fake/selected" \
        "$CASE/wpa/wlan0"
    sh "$NETREC_NET" wifi default >"$CASE/net2.out" 2>"$CASE/net2.err" || true
    assert_file_has fail_default "$NETREC_LOG" "FAILED with default config" || return 1
    timeout 10 sh "$WATCHDOG" >"$CASE/wd.out" 2>"$CASE/wd.err" || true
    assert_file_has wd_fallback "$NETREC_LOG" "FALLBACK TO ANDROID" || return 1
    assert_file_has wd_reboot "$RT_STATE/reboot.log" "reboot -f" || return 1
}

# ===========================================================================
# P2 POSIX ports + wiring / syntax
# ===========================================================================
case_posix_mark_online() {
    rt_case_env "$CASE" || return 1
    _out=$(sh -c '. "$NETREC_ETC/netrec-net.sh"
        NETREC_SSH_PORTS="22 2222 8022"
        mark_online' 2>"$CASE/mark.err")
    _rc=$?
    assert_eq mark_rc "$_rc" 0 || { sed 's/^/      /' "$CASE/mark.err"; return 1; }
    assert_not_has no_badsub "$(cat "$CASE/mark.err" 2>/dev/null)" "bad substitution" || return 1
    assert_file_has banner "$NETREC_LOG" "ssh root@192.168.2.240  (22 or 2222 or 8022)" || return 1
    assert_file_has online_marker "$NETREC_ONLINE" '1' || return 1
    assert_file_has check_status "$CASE/run/netrec.status" "CHECK=online" || return 1
}

case_wiring_syntax_and_timeout() {
    rt_case_env "$CASE" || return 1
    assert_file_has conf_240 "$NURA_DIR/etc/netrec/netrec.conf" "NETREC_TIMEOUT=240" || return 1
    assert_file_has common_240 "$COMMON" "NETREC_TIMEOUT=\${NETREC_TIMEOUT:-240}" || return 1
    assert_file_has watchdog_240 "$WATCHDOG" "default 240" || return 1
    _got=$(env -u NETREC_TIMEOUT NETREC_ETC="$CASE/noetc" NETREC_PATH="$NETREC_PATH" \
        sh -c '. "$1"; printf "%s" "$NETREC_TIMEOUT"' _ "$COMMON" 2>/dev/null)
    assert_eq common_default "$_got" 240 || return 1
    # predicates / non-destructive supervision wiring
    assert_file_has common_assoc "$COMMON" "netrec_wifi_associated()" || return 1
    assert_file_has common_online "$COMMON" "netrec_online_now()" || return 1
    assert_file_has common_start_once "$COMMON" "netrec_wifi_start_once()" || return 1
    assert_file_has common_static "$COMMON" "netrec_apply_static_ip()" || return 1
    assert_file_has common_tick "$COMMON" "netrec_supervision_tick()" || return 1
    assert_file_has init_online "$INIT" "netrec_online_now" || return 1
    assert_file_has init_tick "$INIT" "netrec_supervision_tick" || return 1
    assert_not_has init_old "$(grep -v '^[[:space:]]*#' "$INIT")" 'grep -q "inet "' || return 1
    assert_file_has net_default_only "$NETREC_NET" "wifi default" || return 1
    assert_file_has net_start_once "$NETREC_NET" "netrec_wifi_start_once" || return 1
    assert_not_has net_no_kill "$(grep -v '^[[:space:]]*#' "$NETREC_NET")" "netrec_wifi_stop_supplicant" || return 1
    assert_not_has net_no_bootfallback "$(grep -v '^[[:space:]]*#' "$NETREC_NET")" "NETREC_WIFI_BOOT_FALLBACK" || return 1
    assert_not_has common_no_terminate "$(grep -v '^[[:space:]]*#' "$COMMON")" "terminate" || return 1
    assert_not_has common_no_select "$(grep -v '^[[:space:]]*#' "$COMMON")" "select_network" || return 1
    assert_not_has common_no_enable "$(grep -v '^[[:space:]]*#' "$COMMON")" "enable_network" || return 1
    assert_file_has wifi_boot_cmd "$NURA_DIR/netrec-wifi.sh" "WIFI_BOOT_CMD" || return 1
    for _f in "$COMMON" "$NETREC_NET" "$NURA_DIR/netrec-wifi.sh" "$WATCHDOG" \
              "$INIT" "$RTBIN/wpa_cli" "$RTBIN/iw" "$RTBIN/wpa_supplicant" \
              "$RTBIN/pidof" "$RTBIN/killall" "$RTBIN/pkill" "$RTBIN/netstat" \
              "$RTBIN/reboot" "$RTBIN/sleep" "$FIXBIN/reboot-wifi.sh"; do
        sh -n "$_f" || { echo "syntax failed: $_f"; return 1; }
    done
}

# ===========================================================================
echo "== netrec runtime host unit tests (R28 non-destructive supervision/reboot connect) =="
echo "   nura dir: $NURA_DIR"
echo "   fixtures: $RTBIN"

t "R27 watchdog: ONLINE marker disarms without link/IP/sshd" case_wd_marker
t "R27 watchdog: associated + IPv4 + sshd disarms without ONLINE marker" case_wd_assoc_ip_ssh
t "R27 watchdog: IPv4 + sshd WITHOUT association (stale IP) falls back" case_wd_ip_ssh_no_assoc
t "R27 watchdog: IP only (sshd down) falls back" case_wd_ip_only
t "R27 watchdog: associated + IPv4 but sshd down falls back" case_wd_assoc_ip_no_ssh
t "R27 watchdog: sshd only (no IP) falls back" case_wd_ssh_only
t "R27 watchdog: offline falls back" case_wd_offline
t "R28 supervision: unassociated stale IPv4 flushed, no destructive retry yet" case_supervision_stale_flush
t "R30 supervision: 60s live supplicant kept, reassociate only (no select/enable/kill)" case_supervision_live_retry
t "R28 supervision: 60s missing supplicant started once, no kill" case_supervision_absent_retry
t "R28 supervision: retry once, 180s fallback sets reboot -f" case_supervision_180s_fallback
t "R28 boot: stale ctrl socket cleaned when no daemon is running (no kill)" case_boot_stale_socket_cleanup
t "R28 GUI wifi-connect: same SSID immediate ok + ONLINE + watchdog disarmed" case_gui_connect_same
t "R28 GUI wifi-connect: different SSID saves profile + misc boot-recovery + reboot" case_gui_connect_reboot
t "R30 GUI wifi-connect: no misc device -> error=misc-write-failed, no profile/reboot" case_gui_connect_no_misc
t "R28 GUI wifi-disconnect: remove profile + misc boot-recovery + reboot" case_gui_disconnect
t "R30 boot: bad saved profile -> .bad quarantine + BCB + reboot, no terminate/restart" case_saved_bad_fallback
t "R30 boot: after bad-profile reboot next boot associates once with default config" case_saved_bad_fallback_next_boot
t "R28 boot: saved home SSID uses static IP, no DHCP" case_saved_home_static
t "R23/R28 saved good profile -> DHCP, kept, no fallback" case_saved_good_dhcp
t "R30 bad saved profile then default fail next boot -> rc=1, no ONLINE, watchdog fallback" case_saved_both_fail
t "P2 mark_online: POSIX port banner + CHECK=online" case_posix_mark_online
t "P2/R28 wiring: timeout 240, non-destructive helpers, syntax" case_wiring_syntax_and_timeout

echo
if [ "$FAIL" -eq 0 ]; then
    echo "== result: $PASS passed, 0 failed =="
    exit 0
fi
echo "== result: $PASS passed, $FAIL failed =="
echo "   failed: $FAILED"
exit 1
