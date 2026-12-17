#!/bin/sh
# test-runtime.sh — host-side unit tests for the R23 runtime fixes:
#
#   P0-2  GUI Wi-Fi connect writes the ONLINE marker; netrec-watchdog disarms
#         on ONLINE OR (usable IPv4 + sshd listening), never on only one of
#         the two; failed GUI connect restores the previous network and re-marks
#         online only when association + an IP are back.
#   P1-15 saved Wi-Fi profile failure at boot: quarantine (.bad), fall back to
#         /etc/netrec/wpa_supplicant.conf in the same bring-up, no retry loop;
#         both configs failing keeps the normal watchdog -> Android fallback.
#   P2    POSIX NETREC_SSH_PORTS formatting (no bashism), NETREC_TIMEOUT=240
#         default/config, mark_online still writes ONLINE + CHECK=online.
#
# Everything runs on the host with fake ip/netstat/iw/wpa_cli/wpa_supplicant/
# pidof/killall/sleep/reboot in fixtures/runtime-bin first in PATH; no root, no
# real interface, no device, no /etc or /run writes.  The fixtures are driven
# by tests/fixtures/runtime-bin/* and $RT_STATE.
#
#   tools/nura/tests/test-runtime.sh
#
# Exit 0 = all tests passed.
set -u

TESTS_DIR=$(cd "$(dirname "$0")" && pwd)
NURA_DIR=$(cd "$TESTS_DIR/.." && pwd)
RTBIN="$TESTS_DIR/fixtures/runtime-bin"
FIXBIN="$TESTS_DIR/fixtures/bin"
CTL="$NURA_DIR/gui-netrec-ctl.sh"
NETREC_NET="$NURA_DIR/netrec-net.sh"
WATCHDOG="$NURA_DIR/netrec-watchdog.sh"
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
assert_ne() { # label got notwant
    [ "$2" != "$3" ] && return 0
    printf 'ASSERT-NE   [%s]: got unexpected [%s]\n' "$1" "$2"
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
assert_not_has() { # label haystack needle
    case "$2" in
        *"$3"*) ;;
        *) return 0 ;;
    esac
    printf 'ASSERT-NOT  [%s]: unexpected [%s] in output:\n%s\n' "$1" "$3" "$2"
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
# per-case environment: fixture etc tree, temp run/cache/wpa dirs, fake PATH
# ---------------------------------------------------------------------------
rt_case_env() { # $1 = case dir, $2 = NETREC_TIMEOUT (default 240)
    CASE=$1
    _rto=${2:-240}
    rm -rf "$CASE"
    mkdir -p "$CASE/run" "$CASE/etc" "$CASE/wpa" "$CASE/cache" "$CASE/fake" \
        "$CASE/sys/class/net/wlan0"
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
    cat >"$CASE/etc/wpa_supplicant.conf" <<'EOF'
ctrl_interface=DIR=/run/wpa_supplicant
update_config=0
ap_scan=1

network={
    ssid="MyRouter-2.4G"
    key_mgmt=NONE
    priority=2
}
EOF
    printf 'DEV_CACHE=\nDEV_MISC=%s\nDEV_MODEM=\n' "$CASE/no-misc" \
        >"$CASE/run/netrec.devs"
    : >"$CASE/fake/ip"
    : >"$CASE/fake/calls.log"
    : >"$CASE/fake/udhcpc.calls"
    : >"$CASE/fake/kill.calls"

    _rtpath="$RTBIN:$FIXBIN:$BASEPATH"
    export CASE NETREC_ETC="$CASE/etc" NETREC_RUN="$CASE/run" \
        NETREC_ONLINE="$CASE/run/netrec.online" NETREC_PATH="$_rtpath" \
        NETREC_LOG="$CASE/run/nura-netrec.log" NETREC_LOGFILE="nura-netrec.log" \
        NETREC_DLOG="$CASE/run/nura-dmesg.log" \
        NETREC_RESOLV_CONF="$CASE/resolv.conf" WIFI_RESOLV_CONF="$CASE/resolv.conf" \
        WIFI_CACHE_CONF="$CASE/cache/nura-wifi.conf" WIFI_RUN="$CASE/run" \
        WIFI_IFACE=wlan0 WIFI_SYSFS_ROOT="$CASE/sys" WPA_CTRL_DIR="$CASE/wpa" \
        WPA_SUPPLICANT_BIN=wpa_supplicant WIFI_LOG="$CASE/wifi.log" \
        WIFI_SAVE_CONFIG=1 WIFI_ASSOC_TIMEOUT=1 WIFI_POLL_INTERVAL=0.02 \
        WIFI_CONNECT_DEADLINE=100 \
        WIFI_RESTORE_PREV_TIMEOUT=3 WIFI_RESTORE_BOOT_TIMEOUT=3 \
        WIFI_SCAN_WAIT=1 WIFI_SCAN_BUDGET=2 WIFI_IW_SCAN_TIMEOUT=1 \
        WIFI_DHCP_TRIES=1 WIFI_DHCP_PAUSE=0 \
        WIFI_BOOT_CONF="$CASE/etc/wpa_supplicant.conf" \
        NETREC_CONF="$CASE/etc/netrec.conf" \
        FAKE_IP_STATE="$CASE/fake/ip" \
        FAKE_UDHCPC_CALLS="$CASE/fake/udhcpc.calls" FAKE_UDHCPC_MODE=ok \
        FAKE_KILL_CALLS="$CASE/fake/kill.calls" \
        RT_CALLS="$CASE/fake/calls.log" RT_STATE="$CASE/fake" \
        FAKE_GOOD_SSIDS="MyRouter-2.4G MyRouter-5G HomeNet GoodNet" \
        FAKE_PREV_CONNECTED=0 FAKE_PREV_SSID="HomeNet" FAKE_SSH_LISTEN=0 \
        NETREC_WIFI_LIB="$NURA_DIR/netrec-wifi.sh" FAKE_REAL_SLEEP="$REAL_SLEEP"
    PATH="$_rtpath"
    export PATH
}

write_saved_profile() { # $1 ssid  $2 psk
    mkdir -p "${WIFI_CACHE_CONF%/*}"
    cat >"$WIFI_CACHE_CONF" <<EOF
# /cache/nura-wifi.conf — fixture saved profile
ctrl_interface=DIR=/run/wpa_supplicant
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

wait_log() { # $1 file  $2 needle  [$3 loops]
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
# P0-2: watchdog online criteria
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

case_wd_ip_ssh() {
    rt_case_env "$CASE" 2 || return 1
    rm -f "$NETREC_ONLINE"
    printf 'ip=192.168.2.55\ngw=192.168.2.1\n' >"$FAKE_IP_STATE"
    export FAKE_SSH_LISTEN=1
    timeout 10 sh "$WATCHDOG" >"$CASE/wd.out" 2>"$CASE/wd.err"
    _rc=$?
    assert_eq watchdog_rc "$_rc" 0 || return 1
    assert_file_has disarmed "$NETREC_LOG" "online confirmed" || return 1
    assert_not_has no_fallback "$(cat "$NETREC_LOG" 2>/dev/null)" "FALLBACK TO ANDROID" || return 1
    assert_no_file reboot "$RT_STATE/reboot.log" || return 1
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

case_wd_ssh_only() {
    rt_case_env "$CASE" 2 || return 1
    rm -f "$NETREC_ONLINE"
    : >"$FAKE_IP_STATE"
    export FAKE_SSH_LISTEN=1
    timeout 10 sh "$WATCHDOG" >"$CASE/wd.out" 2>"$CASE/wd.err" || true
    assert_file_has fallback "$NETREC_LOG" "FALLBACK TO ANDROID" || return 1
    assert_file_has reboot "$RT_STATE/reboot.log" "reboot -f" || return 1
    assert_not_has no_disarm "$(cat "$NETREC_LOG" 2>/dev/null)" "online confirmed" || return 1
}

case_wd_offline() {
    rt_case_env "$CASE" 2 || return 1
    rm -f "$NETREC_ONLINE"
    : >"$FAKE_IP_STATE"
    timeout 10 sh "$WATCHDOG" >"$CASE/wd.out" 2>"$CASE/wd.err" || true
    assert_file_has fallback "$NETREC_LOG" "FALLBACK TO ANDROID" || return 1
    assert_file_has reboot "$RT_STATE/reboot.log" "reboot -f" || return 1
}

# ===========================================================================
# P0-2: GUI connect success / restore / failure paths
# ===========================================================================
case_gui_connect_online() {
    rt_case_env "$CASE" || return 1
    _out=$(sh "$CTL" wifi-connect "GoodNet" OPEN 2>"$CASE/ctl.err")
    _rc=$?
    assert_eq ctl_rc "$_rc" 0 || return 1
    assert_has ctl_ok "$_out" 'wifi-connect|ok|ssid=GoodNet|ip=192.168.2.55' || return 1
    assert_file_has state "$CASE/run/wifi.state" 'state=connected' || return 1
    assert_file_has ip_source "$CASE/run/wifi.state" 'ip_source=dhcp' || return 1
    assert_file_has marker "$NETREC_ONLINE" '1' || return 1
    assert_file_has marker_log "$WIFI_LOG" "online: marked $NETREC_ONLINE" || return 1
    # The DHCP lease leaves wlan0 with an IP; with sshd down, only the ONLINE
    # marker can disarm the watchdog.
    export FAKE_SSH_LISTEN=0
    timeout 10 sh "$WATCHDOG" >"$CASE/wd.out" 2>"$CASE/wd.err"
    _wrc=$?
    assert_eq watchdog_rc "$_wrc" 0 || return 1
    assert_file_has wd_disarmed "$NETREC_LOG" "online confirmed" || return 1
    assert_no_file wd_reboot "$RT_STATE/reboot.log" || return 1
}

case_gui_failed_restore_online() {
    rt_case_env "$CASE" || return 1
    export FAKE_PREV_CONNECTED=1 FAKE_PREV_SSID=HomeNet
    _out=$(sh "$CTL" wifi-connect "BadNet" WPA2 "wrong-pass" 2>"$CASE/ctl.err")
    _rc=$?
    assert_eq ctl_rc "$_rc" 1 || return 1
    assert_has ctl_fail "$_out" 'wifi-connect|fail|error=assoc-timeout' || return 1
    assert_file_has state_error "$CASE/run/wifi.state" 'error=assoc-timeout' || return 1
    wait_log "$WIFI_LOG" "restore: connectivity restored" 80 || {
        printf 'restore did not finish; log tail:\n'; tail -n 30 "$WIFI_LOG" 2>/dev/null; return 1; }
    assert_file_has restored "$WIFI_LOG" "restore: connectivity restored" || return 1
    assert_file_has online_mark "$WIFI_LOG" "online: marked $NETREC_ONLINE" || return 1
    assert_file_has marker "$NETREC_ONLINE" '1' || return 1
    assert_file_has enable_prev "$RT_CALLS" "cmd=enable_network 0" || return 1
    assert_file_has disable_prev "$RT_CALLS" "cmd=disable_network 0" || return 1
    assert_file_has remove_new "$RT_CALLS" "cmd=remove_network 1" || return 1
    assert_no_file bad_profile_saved "$WIFI_CACHE_CONF" || return 1
}

case_gui_failed_no_restore() {
    rt_case_env "$CASE" 2 || return 1
    export FAKE_PREV_CONNECTED=0 FAKE_GOOD_SSIDS="HomeNet GoodNet"
    _out=$(sh "$CTL" wifi-connect "BadNet" WPA2 "wrong-pass" 2>"$CASE/ctl.err")
    _rc=$?
    assert_eq ctl_rc "$_rc" 1 || return 1
    assert_has ctl_fail "$_out" 'wifi-connect|fail|error=assoc-timeout' || return 1
    wait_log "$WIFI_LOG" "restore: done" 80 || {
        printf 'restore did not finish; log tail:\n'; tail -n 30 "$WIFI_LOG" 2>/dev/null; return 1; }
    assert_file_has not_restored "$WIFI_LOG" "restore: connectivity NOT restored" || return 1
    assert_no_file marker "$NETREC_ONLINE" || return 1
    # no usable network left -> watchdog falls back to Android at the deadline
    timeout 10 sh "$WATCHDOG" >"$CASE/wd.out" 2>"$CASE/wd.err" || true
    assert_file_has wd_fallback "$NETREC_LOG" "FALLBACK TO ANDROID" || return 1
    assert_file_has wd_reboot "$RT_STATE/reboot.log" "reboot -f" || return 1
}

# ===========================================================================
# P1-15: boot-time saved profile fallback
# ===========================================================================
case_saved_bad_fallback() {
    rt_case_env "$CASE" || return 1
    write_saved_profile "BadNet" "secret123"
    export FAKE_GOOD_SSIDS="MyRouter-2.4G MyRouter-5G"
    sh "$NETREC_NET" wifi >"$CASE/net.out" 2>"$CASE/net.err"
    _rc=$?
    assert_eq net_rc "$_rc" 0 || { sed 's/^/      /' "$CASE/net.err" | tail -n 30; return 1; }
    assert_no_file saved_gone "$WIFI_CACHE_CONF" || return 1
    assert_file_has bad_renamed "$WIFI_CACHE_CONF.bad" "BadNet" || return 1
    assert_file_has fail_log "$NETREC_LOG" "saved profile FAILED" || return 1
    assert_file_has quarantine_log "$NETREC_LOG" "quarantined bad saved profile" || return 1
    assert_file_has fallback_conf "$NETREC_LOG" "fallback supplicant config $CASE/etc/wpa_supplicant.conf" || return 1
    assert_file_has assoc_log "$NETREC_LOG" "wifi: IP 192.168.2.240/24 up" || return 1
    assert_file_has online_marker "$NETREC_ONLINE" '1' || return 1
    assert_file_has resolv "$NETREC_RESOLV_CONF" "nameserver 192.168.2.1" || return 1
    assert_file_has ip_state "$FAKE_IP_STATE" "ip=192.168.2.240" || return 1
    assert_file_has first_supp "$RT_CALLS" "wpa_supplicant -B -Dnl80211 -i wlan0 -c $WIFI_CACHE_CONF" || return 1
    assert_file_has second_supp "$RT_CALLS" "wpa_supplicant -B -Dnl80211 -i wlan0 -c $CASE/etc/wpa_supplicant.conf" || return 1
    assert_file_has killed_bad "$RT_CALLS" "killall wpa_supplicant" || return 1
    # second call: bad profile already quarantined -> default config directly,
    # no fallback loop over the bad profile.
    sh "$NETREC_NET" wifi >>"$CASE/net.out" 2>>"$CASE/net.err"
    _rc2=$?
    assert_eq net_rc2 "$_rc2" 0 || return 1
    assert_eq failed_count "$(grep -c 'saved profile FAILED' "$NETREC_LOG" 2>/dev/null)" 1 || return 1
    assert_eq bad_files "$(ls "$CASE"/cache/*.bad 2>/dev/null | wc -l | tr -d ' ')" 1 || return 1
}

case_saved_good_dhcp() {
    rt_case_env "$CASE" || return 1
    write_saved_profile "HomeNet" "secret123"
    export FAKE_GOOD_SSIDS="MyRouter-2.4G MyRouter-5G HomeNet"
    sh "$NETREC_NET" wifi >"$CASE/net.out" 2>"$CASE/net.err"
    _rc=$?
    assert_eq net_rc "$_rc" 0 || return 1
    assert_file saved_kept "$WIFI_CACHE_CONF" || return 1
    assert_no_file no_bad "$WIFI_CACHE_CONF.bad" || return 1
    assert_file_has dhcp_log "$NETREC_LOG" "DHCP ok, IP 192.168.2.55" || return 1
    assert_file_has online_marker "$NETREC_ONLINE" '1' || return 1
    assert_file_has saved_supp "$RT_CALLS" "wpa_supplicant -B -Dnl80211 -i wlan0 -c $WIFI_CACHE_CONF" || return 1
    assert_not_has no_fallback "$(cat "$NETREC_LOG" 2>/dev/null)" "saved profile FAILED" || return 1
    assert_not_has no_kill "$(cat "$RT_CALLS" 2>/dev/null)" "killall wpa_supplicant" || return 1
}

case_saved_both_fail() {
    rt_case_env "$CASE" 2 || return 1
    write_saved_profile "BadNet" "secret123"
    export FAKE_GOOD_SSIDS="HomeNet GoodNet"
    sh "$NETREC_NET" wifi >"$CASE/net.out" 2>"$CASE/net.err"
    _rc=$?
    assert_eq net_rc "$_rc" 1 || return 1
    assert_file_has bad_renamed "$WIFI_CACHE_CONF.bad" "BadNet" || return 1
    assert_file_has fail_saved "$NETREC_LOG" "saved profile FAILED" || return 1
    assert_file_has fail_default "$NETREC_LOG" "FAILED with default config" || return 1
    assert_no_file no_marker "$NETREC_ONLINE" || return 1
    assert_not_has no_ip "$(cat "$FAKE_IP_STATE" 2>/dev/null)" "ip=" || return 1
    # total failure leaves the normal safety net in place: watchdog -> Android
    timeout 10 sh "$WATCHDOG" >"$CASE/wd.out" 2>"$CASE/wd.err" || true
    assert_file_has wd_fallback "$NETREC_LOG" "FALLBACK TO ANDROID" || return 1
    assert_file_has wd_reboot "$RT_STATE/reboot.log" "reboot -f" || return 1
}

# ===========================================================================
# P2: POSIX ports, timeout 240, mark_online banner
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

case_posix_busybox_ash() {
    # Optional extra check with the image's own busybox ash (qemu-user).
    rt_case_env "$CASE" || return 1
    _qemu=$(command -v qemu-aarch64-static 2>/dev/null || true)
    _bb=""
    for _cand in "${NETREC_SSH_TEST_BUSYBOX:-}" \
                 "$NURA_DIR/../../../mi6-src/r13/build/root/bin/busybox.static" \
                 "$HOME/mi6-src/r13/build/root/bin/busybox.static"; do
        [ -n "$_cand" ] && [ -x "$_cand" ] && { _bb=$_cand; break; }
    done
    if [ -n "$_qemu" ] && [ -n "$_bb" ]; then
        "$_qemu" "$_bb" sh -c '. "$NETREC_ETC/netrec-net.sh"
            NETREC_SSH_PORTS="22 2222 8022"
            mark_online' >"$CASE/bb.out" 2>"$CASE/bb.err" || {
            sed 's/^/      /' "$CASE/bb.err"; return 1; }
        assert_file_has busybox_banner "$NETREC_LOG" "ssh root@192.168.2.240  (22 or 2222 or 8022)" || return 1
        assert_file_has busybox_online "$NETREC_ONLINE" '1' || return 1
    fi
    _code=$(grep -v '^[[:space:]]*#' "$NETREC_NET" 2>/dev/null)
    assert_not_has no_bashism "$_code" 'NETREC_SSH_PORTS//' || return 1
}

case_timeout_240() {
    rt_case_env "$CASE" || return 1
    assert_file_has conf_240 "$NURA_DIR/etc/netrec/netrec.conf" "NETREC_TIMEOUT=240" || return 1
    assert_file_has common_240 "$NURA_DIR/netrec-common.sh" "NETREC_TIMEOUT=\${NETREC_TIMEOUT:-240}" || return 1
    assert_file_has watchdog_240 "$NURA_DIR/netrec-watchdog.sh" "default 240" || return 1
    _got=$(env -u NETREC_TIMEOUT NETREC_ETC="$CASE/noetc" NETREC_PATH="$NETREC_PATH" \
        sh -c '. "$1"; printf "%s" "$NETREC_TIMEOUT"' _ "$NURA_DIR/netrec-common.sh" 2>/dev/null)
    assert_eq common_default "$_got" 240 || return 1
}

case_syntax() {
    for _f in "$NURA_DIR/netrec-common.sh" "$NURA_DIR/netrec-net.sh" \
              "$NURA_DIR/netrec-wifi.sh" "$NURA_DIR/netrec-watchdog.sh" \
              "$NURA_DIR/init" "$RTBIN/wpa_cli" "$RTBIN/iw" "$RTBIN/wpa_supplicant" \
              "$RTBIN/pidof" "$RTBIN/killall" "$RTBIN/pkill" "$RTBIN/netstat" \
              "$RTBIN/reboot" "$RTBIN/sleep"; do
        sh -n "$_f" || { echo "syntax failed: $_f"; return 1; }
    done
}

# ===========================================================================
# run
# ===========================================================================
echo "== netrec runtime host unit tests (R23 P0-2 / P1-15 / P2) =="
echo "   nura dir: $NURA_DIR"
echo "   fixtures: $RTBIN"

t "P0-2 watchdog: ONLINE marker disarms without IP/sshd" case_wd_marker
t "P0-2 watchdog: wlan0 IP + sshd disarms without ONLINE marker" case_wd_ip_ssh
t "P0-2 watchdog: IP only (sshd down) still falls back to Android" case_wd_ip_only
t "P0-2 watchdog: sshd only (no IP) still falls back to Android" case_wd_ssh_only
t "P0-2 watchdog: offline falls back to Android" case_wd_offline
t "P0-2 GUI ctl wifi-connect success -> ONLINE marker -> watchdog disarmed" case_gui_connect_online
t "P0-2 GUI failed connect -> prompt assoc-timeout, restore prev + ONLINE" case_gui_failed_restore_online
t "P0-2 GUI failed connect, no restore -> no ONLINE, watchdog fallback" case_gui_failed_no_restore
t "P1-15 bad saved profile -> quarantined .bad + default fallback + ONLINE" case_saved_bad_fallback
t "P1-15 good saved profile -> DHCP, kept, no fallback" case_saved_good_dhcp
t "P1-15 both saved+default fail -> rc=1, no ONLINE, watchdog fallback" case_saved_both_fail
t "P2 mark_online: POSIX port banner + CHECK=online" case_posix_mark_online
t "P2 POSIX: image busybox ash mark_online + no bashism" case_posix_busybox_ash
t "P2 NETREC_TIMEOUT: conf 240 / common default 240 / watchdog comment" case_timeout_240
t "syntax: sh -n for runtime scripts + fixtures" case_syntax

echo
if [ "$FAIL" -eq 0 ]; then
    echo "== result: $PASS passed, 0 failed =="
    exit 0
fi
echo "== result: $PASS passed, $FAIL failed =="
echo "   failed: $FAILED"
exit 1
