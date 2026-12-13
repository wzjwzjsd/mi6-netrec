#!/bin/sh
# Nura netrec recovery — modem + Wi-Fi + sshd bring-up.
#
# Usage: netrec-net.sh full     # daemons, modem start, ath10k, wpa, ip, sshd
#        netrec-net.sh wifi     # only re-do wpa_supplicant + IP
#        netrec-net.sh daemons  # only (re)start qrtr/rmtfs/tqftpserv/pd-mapper
#
# Called by /init (full) and by /sbin/netrec-ctl (retry).

# shellcheck disable=SC1091
. /etc/netrec/netrec-common.sh
# shellcheck disable=SC1091
. /etc/netrec/netrec-devs.sh
# shellcheck disable=SC1091
. /etc/netrec/netrec-fw.sh
# discovery results written by /init
[ -r /run/netrec.devs ] && . /run/netrec.devs
# R17: Wi-Fi scan/connect backend.  netrec-net.sh only needs the saved-profile
# helpers (a GUI "wifi-connect" writes /cache/nura-wifi.conf, which the next
# boot prefers over the built-in open-SSID config).  Optional: an older image
# without the file keeps working with /etc/netrec/wpa_supplicant.conf.
# shellcheck disable=SC1091
[ -r "$NETREC_ETC/netrec-wifi.sh" ] && . "$NETREC_ETC/netrec-wifi.sh"
# R19: per-boot SSH login code + dropbear launch (netrec_ssh_start).  Optional:
# an older image without the file falls back to the R13 pubkey-only start.
# shellcheck disable=SC1091
[ -r "$NETREC_ETC/netrec-ssh.sh" ] && . "$NETREC_ETC/netrec-ssh.sh"

RPROC=""

rproc_find() {
    RPROC=""
    for _r in /sys/class/remoteproc/remoteproc*; do
        [ -e "$_r" ] || continue
        _name=$(cat "$_r/name" 2>/dev/null)
        case "$_name" in
            *mss*|*modem*|*mpss*|*4080000*) RPROC=$_r; break ;;
        esac
    done
    # fallback: exactly one remoteproc on this SoC = the mss one
    if [ -z "$RPROC" ]; then
        _n=0; _only=""
        for _r in /sys/class/remoteproc/remoteproc*; do
            [ -e "$_r" ] || continue
            _n=$((_n + 1)); _only=$_r
        done
        if [ "$_n" -eq 1 ]; then RPROC=$_only; log "rproc: fallback (single rproc) $RPROC name=$(cat "$RPROC/name" 2>/dev/null)"; fi
    fi
    [ -n "$RPROC" ]
}

rproc_state() { cat "$RPROC/state" 2>/dev/null; }
rproc_running() { [ -n "$RPROC" ] && [ "$(rproc_state)" = "running" ]; }

deferred_list() {
    [ -r /sys/kernel/debug/devices_deferred ] || return 0
    cat /sys/kernel/debug/devices_deferred 2>/dev/null
}

# Force the driver core to retry deferred probes (equivalent of a manual
# drivers_probe poke) — needed when no other driver probe triggers a retry.
poke_deferred() {
    for _dev in /sys/bus/platform/devices/*; do
        [ -e "$_dev" ] || continue
        _n=${_dev##*/}
        case "$_n" in
            *mss*|*smem*|*rpm*|*glink*|*tcsr*|*hwspin*|4080000.remoteproc)
                echo "$_n" > /sys/bus/platform/drivers_probe 2>/dev/null ;;
        esac
    done
    return 0
}

# Wait up to N seconds for the mss remoteproc to appear, poking deferred probes.
rproc_wait() {
    _limit=${1:-90}
    _w=0
    while [ "$_w" -lt "$_limit" ]; do
        rproc_find && { log "rproc: found $RPROC"; return 0; }
        poke_deferred
        case $_w in 0|20|50|80) dump_rproc_topology "wait ${_w}s" ;; esac
        sleep 2
        _w=$((_w + 2))
    done
    rproc_find
}

dump_rproc_topology() {
    {
        echo "=== rproc topology ($*) ==="
        echo "--- /sys/class/remoteproc ---"; ls -la /sys/class/remoteproc 2>&1
        for _rr in /sys/class/remoteproc/remoteproc*; do [ -e "$_rr" ] && echo "$_rr name=$(cat "$_rr/name" 2>/dev/null) state=$(cat "$_rr/state" 2>/dev/null)"; done
        echo "--- /sys/class (rem*) ---"; ls /sys/class 2>/dev/null | grep -i rem 2>&1
        echo "--- platform driver bind ---"; ls -la /sys/bus/platform/drivers/qcom-q6v5-mss/ 2>&1
        echo "--- platform device ---"; ls -la /sys/bus/platform/devices/4080000.remoteproc/ 2>&1 | head -20
        echo "--- devices/platform ---"; ls -d /sys/devices/platform/*remoteproc* /sys/devices/platform/soc/*remoteproc* 2>&1
        echo "--- deferred ---"; cat /sys/kernel/debug/devices_deferred 2>&1
        echo "--- rproc dmesg ---"; dmesg 2>/dev/null | grep -iE "remoteproc|q6v5|smp2p|smem|scm|PAS" | tail -n 40
    } >>"$LOG" 2>&1
}

dump_modem_diag() {
    {
        echo "=== $* ==="
        echo "--- /sys/class/remoteproc ---"; ls -l /sys/class/remoteproc/ 2>&1
        echo "--- deferred ---"; deferred_list 2>&1
        echo "--- rproc platform devices ---"
        for d in /sys/bus/platform/devices/*mss* /sys/bus/platform/devices/4080000.remoteproc; do
            [ -e "$d" ] || continue
            echo "$d driver=$(readlink "$d/driver" 2>/dev/null)"
        done
        echo "--- dmesg ---"
        dmesg 2>/dev/null | grep -iE "q6v5|remoteproc|scm|smp2p|mba|smem|rpm|glink|auth|TZ|failed|error" | tail -n 80
    } >>"$LOG" 2>&1
    dump_dmesg
}

wlan_exists() { [ -d "/sys/class/net/$NETREC_IFACE" ]; }
wpa_connected() {
    iw dev "$NETREC_IFACE" link 2>/dev/null | grep -q '^Connected'
}
ssh_listening() {
    netstat -lnt 2>/dev/null | grep -Eq ':(22|2222)[[:space:]]'
}
ip_assigned() {
    ip addr show dev "$NETREC_IFACE" 2>/dev/null | grep -q "inet $NETREC_IP/"
}
# any usable IPv4 address (a saved Wi-Fi profile may come up via DHCP, so the
# online check cannot require the NETREC_IP literal; link-local 169.254.x is
# not a usable address)
ip_any_assigned() {
    ip addr show dev "$NETREC_IFACE" 2>/dev/null | awk '
        /inet / {
            split($2, a, "/")
            if (a[1] !~ /^169\.254\./) found = 1
        }
        END { exit !found }'
}

# wpa_supplicant config to use: a profile saved by a successful GUI connect
# (/cache/nura-wifi.conf, may contain a WPA-PSK network) wins over the
# built-in open-SSID config shipped in /etc/netrec.
wpa_profile_path() {
    if type wifi_saved_conf_path >/dev/null 2>&1; then
        _saved=$(wifi_saved_conf_path 2>/dev/null) || _saved=""
        if [ -n "$_saved" ]; then
            printf '%s' "$_saved"
            return 0
        fi
    fi
    printf '%s' /etc/netrec/wpa_supplicant.conf
}

load_base_modules() {
    stage 3 "kernel modules"
    # Dependency order matters on msm8998 (all of these are =m in the pmOS
    # config, no udev in the initramfs -> we must load them explicitly):
    #   qcom_hwspinlock -> tcsr-mutex used by qcom,smem
    #   smp2p           -> IRQ domain for mss remoteproc's fatal/ready/etc IRQs
    #                      (without it: "qcom-q6v5-mss: IRQ fatal not found")
    #   qcom_q6v5_mss   -> the remoteproc driver itself
    run_capture modprobe qcom_hwspinlock
    run_capture modprobe smp2p
    # input evdev is a module in the pmOS config; without it /dev/input/event*
    # never appears and the touch GUI cannot work.
    run_capture modprobe evdev
    # IPA stays blacklisted: the image carries no ipa_fws firmware and the
    # modem boots fine without it once the DTB reserved-memory layout is right.
    run_capture modprobe qcom_q6v5_mss
    rproc_find || log "modules: mss remoteproc device not found yet"
    run_capture modprobe qrtr
    run_capture modprobe qrtr-smd
    run_capture modprobe rmtfs_mem
    # display console (non-fatal, background: tty1 console / future GUI)
    ( modprobe msm >>"$LOG" 2>&1; log "modules: msm (display) loaded" ) &
    ( modprobe i2c-qup >>"$LOG" 2>&1; modprobe rmi_i2c >>"$LOG" 2>&1; \
      log "modules: touch (qup+rmi4) loaded" ) &
    log "modules: base loaded, rproc=$RPROC"
    return 0
}

start_daemons() {
    stage 3 "qrtr/rmtfs/tqftpserv/pd-mapper/diag-router"
    # tqftpserv first, then rmtfs (matches pmOS openrc ordering)
    if ! pidof tqftpserv >/dev/null 2>&1; then
        tqftpserv >>"$LOG" 2>&1 &
        log "daemon: tqftpserv started pid $!"
    fi
    # rmtfs -s needs the mss remoteproc to exist; it is started later, right
    # before the modem boot (see start_rmtfs).
    if [ -x /usr/bin/pd-mapper ] && ! pidof pd-mapper >/dev/null 2>&1; then
        pd-mapper >>"$LOG" 2>&1 &
        log "daemon: pd-mapper started pid $!"
    fi
    if [ -x /usr/bin/diag-router ] && ! pidof diag-router >/dev/null 2>&1; then
        diag-router >>"$LOG" 2>&1 &
        log "daemon: diag-router started pid $!"
    fi
    sleep 1
    return 0
}

start_rmtfs() {
    pidof rmtfs >/dev/null 2>&1 && return 0
    # -s: track mss remoteproc; -P: raw EFS partitions via by-partlabel;
    # -r: never write the stock EFS partitions (safety)
    # -v logs EFS/QMI traffic (needed to see whether the modem's early EFS
    # reads are served); drop -r so the modem may write fsg/modemst as on
    # Android (all EFS partitions are backed up on the host).
    rmtfs -s -P -v >>"$LOG" 2>&1 &
    sleep 1
    if pidof rmtfs >/dev/null 2>&1; then
        log "daemon: rmtfs -s -P -r started pid $(pidof rmtfs)"
        return 0
    fi
    log "daemon: rmtfs failed to start (see log)"
    return 1
}

start_modem() {
    stage 4 "start modem remoteproc (mpss)"
    rproc_wait 90 || { log "modem: no remoteproc device after 90s"; dump_modem_diag "no rproc"; return 1; }
    start_rmtfs || log "modem: continuing without rmtfs (EFS may fail)"
    # give the QRTR/EFS services a moment to settle before the modem boots
    sleep 2
    _try=1
    while [ "$_try" -le 3 ]; do
        log "modem: start attempt $_try (rproc=$RPROC state=$(rproc_state))"
        echo start >"$RPROC/state" 2>>"$LOG"
        if wait_for 15 rproc_running; then
            log "modem: running after attempt $_try (state=$(rproc_state))"
            start_rmtfs || true
            dump_dmesg
            return 0
        fi
        log "modem: attempt $_try did not reach running (state=$(rproc_state))"
        dmesg 2>/dev/null | grep -iE "q6v5|remoteproc|mba|mpss|auth|PAS|scm|ready|halt" | tail -n 25 >>"$LOG" 2>&1
        echo stop >"$RPROC/state" 2>/dev/null
        sleep 2
        _try=$((_try + 1))
    done
    log "modem: FAILED to reach running after 3 attempts (state=$(rproc_state))"
    dump_modem_diag "start failed x3"
    return 1
}

start_modem_with_retry() {
    start_modem && return 0
    dump_modem_diag "first start failed"
    # retry: reload q6v5 stack (hwspinlock/smem ordering) then stock Xiaomi MBA/wlanmdsp
    log "modem: retry: reload qcom_hwspinlock + smp2p + qcom_q6v5_mss"
    modprobe qcom_hwspinlock >>"$LOG" 2>&1
    modprobe smp2p >>"$LOG" 2>&1
    modprobe -r qcom_q6v5_mss >>"$LOG" 2>&1
    modprobe qcom_q6v5_mss >>"$LOG" 2>&1
    rproc_wait 30 || dump_modem_diag "no rproc after reload"
    log "modem: retry with stock firmware from modem partition"
    fw_prefer_stock || return 1
    [ -n "$RPROC" ] && echo stop >"$RPROC/state" 2>/dev/null
    sleep 1
    stage 4 "start modem remoteproc (mpss, stock fw retry)"
    [ -n "$RPROC" ] && echo start >"$RPROC/state" 2>>"$LOG"
    if wait_for 40 rproc_running; then
        log "modem: running after stock-fw retry"
        dump_dmesg
        return 0
    fi
    log "modem: FAILED after retry (state=$(rproc_state))"
    dump_dmesg
    return 1
}

start_wlan() {
    stage 5 "ath10k_snoc -> wlan0"
    run_capture modprobe ath10k_snoc
    if wait_for 40 wlan_exists; then
        log "wlan: $NETREC_IFACE appeared"
        ip link set "$NETREC_IFACE" up 2>>"$LOG"
        return 0
    fi
    log "wlan: $NETREC_IFACE did not appear (WLFW/board firmware problem?)"
    dmesg | grep -iE 'ath10k|wlfw|qmi|wcn' | tail -n 30 >>"$LOG" 2>&1
    dump_dmesg
    return 1
}

start_wifi() {
    # R17: a Wi-Fi profile saved by the touch GUI (netrec-ctl.sh wifi-connect
    # -> /cache/nura-wifi.conf, may be a WPA-PSK AP) wins over the built-in
    # open-SSID config.  With a saved profile the address comes from DHCP first
    # and the netrec.conf static address is the fallback; the stock open-SSID
    # path keeps the mandatory static IP unchanged.
    _wpa_conf=$(wpa_profile_path)
    _saved_profile=0
    [ "$_wpa_conf" = "/etc/netrec/wpa_supplicant.conf" ] || _saved_profile=1
    if [ "$_saved_profile" = "1" ]; then
        stage 6 "wifi: saved profile $_wpa_conf (DHCP + static fallback)"
    else
        stage 6 "associate $NETREC_SSID_PRIMARY / $NETREC_SSID_SECONDARY"
    fi
    log "wifi: supplicant config $_wpa_conf (saved=$_saved_profile)"
    pidof wpa_supplicant >/dev/null 2>&1 || {
        ip link set "$NETREC_IFACE" up 2>>"$LOG"
        wpa_supplicant -B -Dnl80211 -i "$NETREC_IFACE" \
            -c "$_wpa_conf" -P /run/wpa_supplicant.pid \
            >>"$LOG" 2>&1
        sleep 2
    }
    if ! wait_for 45 wpa_connected; then
        log "wifi: not associated, one reassociate retry"
        wpa_cli -p /run/wpa_supplicant -i "$NETREC_IFACE" reassociate >>"$LOG" 2>&1
        wait_for 20 wpa_connected || {
            log "wifi: FAILED to associate ($_wpa_conf)"
            iw dev "$NETREC_IFACE" scan 2>/dev/null | grep SSID >>"$LOG" 2>&1
            return 1
        }
    fi
    log "wifi: associated: $(iw dev "$NETREC_IFACE" link 2>/dev/null | tr '\n' ' ' | cut -c1-200)"
    if [ "$_saved_profile" = "1" ]; then
        stage 6 "wifi: DHCP (saved profile), static $NETREC_IP fallback"
        if type wifi_apply_dhcp >/dev/null 2>&1 && wifi_apply_dhcp; then
            _dhcp_ip=$(ip -4 addr show dev "$NETREC_IFACE" 2>/dev/null |
                awk '/inet /{sub(/\/.*/, "", $2); print $2; exit}')
            log "wifi: DHCP ok, IP ${_dhcp_ip:-?}"
            return 0
        fi
        log "wifi: DHCP failed, falling back to static $NETREC_IP/$NETREC_PREFIX"
        if type wifi_apply_static >/dev/null 2>&1 && wifi_apply_static; then
            log "wifi: static IP $NETREC_IP/$NETREC_PREFIX up for saved profile"
            return 0
        fi
        log "wifi: saved-profile address setup FAILED (DHCP + static)"
        return 1
    fi
    stage 6 "configure static IP $NETREC_IP/$NETREC_PREFIX gw $NETREC_GW"
    ip addr flush dev "$NETREC_IFACE" 2>>"$LOG"
    ip addr add "$NETREC_IP/$NETREC_PREFIX" dev "$NETREC_IFACE" 2>>"$LOG"
    ip link set "$NETREC_IFACE" up
    ip route add default via "$NETREC_GW" 2>>"$LOG" || \
        ip route replace default via "$NETREC_GW" 2>>"$LOG"
    printf 'nameserver %s\n' "$NETREC_DNS" >/etc/resolv.conf
    if wait_for 5 ip_assigned; then
        log "wifi: IP $NETREC_IP/$NETREC_PREFIX up, gw $NETREC_GW"
        return 0
    fi
    log "wifi: IP assignment failed"
    return 1
}

start_sshd() {
    # R19: netrec_ssh_start does everything (per-boot 6-digit code + sha512
    # hash in /etc/shadow, publish to /cache + status + log, start dropbear
    # with -R -E -p 22 -p 2222 -P ... and wait for the listeners).
    if type netrec_ssh_start >/dev/null 2>&1; then
        netrec_ssh_start
        return $?
    fi
    # Legacy fallback for images built before R19 (pubkey login only).
    stage 7 "dropbear sshd"
    mkdir -p /etc/dropbear /root/.ssh /run
    chmod 700 /etc/dropbear /root/.ssh 2>/dev/null
    chmod 600 /root/.ssh/authorized_keys 2>/dev/null
    # dropbear daemonizes by default (-R creates host keys on first start)
    dropbear -R -E -p 22 -p 2222 -P /run/dropbear.pid >>"$LOG" 2>&1
    sleep 1
    if wait_for 10 ssh_listening; then
        log "sshd: dropbear listening on $NETREC_SSH_PORTS"
        return 0
    fi
    log "sshd: dropbear did not listen (see log)"
    return 1
}

# ---- success / fallback ---------------------------------------------------
mark_online() {
    echo 1 >"$ONLINE"
    status_set CHECK "online"
    # Clear the Android bootloader control block so a plain reboot returns to
    # the normal system instead of recovery (BCB stored in first 4 KiB of misc).
    _misc=${DEV_MISC:-$NETREC_MISC_FALLBACK}
    if [ -b "$_misc" ]; then
        log "online: clearing misc BCB on $_misc (was '$(read_bcb "$_misc")')"
        write_bcb "$_misc" "" && log "online: misc BCB cleared (reboot -> Android)"
    else
        log "online: WAIT no misc device ($_misc) - cannot clear BCB"
    fi
    dump_dmesg
    log "=============================================="
    log " Nura netrec recovery READY"
    log "   ssh root@$NETREC_IP  (${NETREC_SSH_PORTS// / or })"
    log "   log: /cache/$NETREC_LOGFILE"
    log "   ctl: netrec-ctl {status|log|dmesg|retry-net|reboot-android}"
    log "=============================================="
    return 0
}

do_full() {
    load_base_modules
    start_daemons
    if start_modem_with_retry; then
        status_set MODEM running
    else
        status_set MODEM failed
        log "modem: continuing in degraded mode (logs still go to /cache)"
    fi
    start_wlan || true
    if wlan_exists; then
        start_wifi || true
    fi
    start_sshd || true
    if [ -f "$ONLINE" ] || { ip_any_assigned && ssh_listening; }; then
        mark_online
        return 0
    fi
    log "net: bring-up incomplete: modem=$(rproc_state) wlan=$([ -d /sys/class/net/$NETREC_IFACE ] && echo yes || echo no) ip=$(ip_any_assigned && echo yes || echo no) ssh=$(ssh_listening && echo yes || echo no)"
    dump_dmesg
    return 1
}

case "$1" in
    full|"") do_full ;;
    daemons) load_base_modules; start_daemons ;;
    modem) start_modem_with_retry ;;
    wlan) start_wlan ;;
    wifi)
        ip link set "$NETREC_IFACE" up 2>/dev/null
        start_wifi && mark_online
        ;;
    sshd) start_sshd ;;
    *) echo "usage: $0 {full|daemons|modem|wlan|wifi|sshd}" >&2; exit 2 ;;
esac
