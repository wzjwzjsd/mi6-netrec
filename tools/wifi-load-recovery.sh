#!/sbin/sh
# netrec v9 loader — hybrid recovery (stock 4.4.78-perf-g075c3f9 kernel + TWRP ramdisk)
# 目标：挂载 stock vendor 用户态 → 起 QMI 服务端（rmt_storage/tftp_server/pd-mapper/pm-service/pm-proxy）
#       → open /dev/subsys_modem 触发 modem 上电 → cnss-daemon → insmod wlan.ko → iw 连开放 SSID → 静态 IP → adbd tcp
# 日志：/cache/netrec.log；各服务日志 /cache/netrec-*.log
set -u

LOG=/cache/netrec.log
STATUS=/cache/netrec.status
log() { echo "[$(date +%H:%M:%S 2>/dev/null)] $*" >>"$LOG" 2>/dev/null; echo "$*"; }
finish() { echo "RESULT=$1" >>"$STATUS" 2>/dev/null; }

SSID1="MyRouter-2.4G"
SSID2="MyRouter-5G"
IP="192.168.2.240"
GW="192.168.2.1"

exec 8>>"$LOG"
log "=== netrec v9 start ==="

# ---------- 0. 挂载检查（init 的 on fs 已完成） ----------
for m in /system /firmware /persist /cache; do
    if grep -q " $m " /proc/mounts; then log "mount ok: $m"; else log "WARN mount missing: $m"; fi
done
# /persist 兜底挂载（tftp_server/rmt_storage 需要 /persist/rfs 等）
if ! grep -q " /persist " /proc/mounts; then
    mkdir -p /persist 2>/dev/null
    mount -t ext4 -o rw /dev/block/bootdevice/by-name/persist /persist 2>>"$LOG" && log "mounted /persist fallback" || log "WARN /persist 挂载失败"
fi
[ -f /persist/rfs/shared/server_info.txt ] && log "server_info: $(cat /persist/rfs/shared/server_info.txt)" || log "WARN no /persist/rfs/shared/server_info.txt"

# ---------- 1. 等 TWRP UI 起来，再补 stock 路径（不做 bind mount，避免干扰 TWRP 自己加载 /vendor/lib64） ----------
log "等待 TWRP UI 稳定（15s）..."
sleep 15
# 只补 stock 二进制会用到的绝对路径；/vendor/lib64 保留 TWRP 自己的（stock 二进制靠 LD_LIBRARY_PATH）
[ -e /vendor/rfs ]    || ln -s /system/vendor/rfs /vendor/rfs
[ -e /vendor/etc ]    || ln -s /system/vendor/etc /vendor/etc
[ -e /vendor/firmware ] || ln -s /system/vendor/firmware /vendor/firmware
[ -e /vendor/firmware/wlan/qca_cld/WCNSS_qcom_cfg.ini ] || {
    mkdir -p /vendor/firmware/wlan/qca_cld 2>/dev/null
    ln -sf /system/vendor/etc/wifi/WCNSS_qcom_cfg.ini /vendor/firmware/wlan/qca_cld/WCNSS_qcom_cfg.ini 2>/dev/null
}
log "vendor: rfs=$(ls -ld /vendor/rfs 2>&1 | head -1)"
log "rfs firmware link: $(ls -l /vendor/rfs/msm/mpss/readonly/firmware 2>&1)"

# ---------- 2. 按 Android 的顺序启动 QMI 服务端（全部后台 + 独立日志） ----------
start_svc() { # $1=name $2=path [args...]
    local n="$1" p="$2"; shift 2
    if [ ! -x "$p" ]; then log "FAIL $n: $p not executable"; return 1; fi
    ( LD_LIBRARY_PATH=/system/lib64:/system/vendor/lib64 "$p" "$@" >>"/cache/netrec-$n.log" 2>&1 & ) 2>>"$LOG"
    log "started $n: $p $*"
    return 0
}
start_svc rmt_storage /system/vendor/bin/rmt_storage
sleep 1
start_svc tftp_server /system/vendor/bin/tftp_server
sleep 1
start_svc pd-mapper /system/vendor/bin/pd-mapper
sleep 1
start_svc pm-service /system/vendor/bin/pm-service
sleep 1
start_svc pm-proxy /system/vendor/bin/pm-proxy
sleep 2
ps 2>/dev/null | grep -E "rmt_storage|tftp_server|pd-mapper|pm-service|pm-proxy" | grep -v grep >>"$LOG" 2>&1

# ---------- 5. insmod stock WLAN 驱动 ----------
KO=""
for c in /system/lib/modules/qca_cld3_wlan.ko /system/vendor/lib/modules/qca_cld3_wlan.ko /sbin/netrec/lib/modules/qca_cld3_wlan.ko; do
    [ -f "$c" ] && { KO=$c; break; }
done
if grep -qw wlan /proc/modules 2>/dev/null; then
    log "wlan 模块已加载"
elif [ -n "$KO" ]; then
    log "insmod $KO"
    insmod "$KO" 2>>"$LOG" && log "insmod OK" || log "insmod FAIL"
else
    log "FAIL 找不到 qca_cld3_wlan.ko"
fi
dmesg 2>/dev/null | grep -iE 'wlan: Loading driver|wlan: driver loaded|icnss|QMI Server Connected|wlan_pd|wlan0' | tail -20 >>"$LOG" 2>&1


# ---------- 3. 创建 /dev/subsys_modem 并 open（触发 __subsystem_get → modem 上电） ----------
DEV=/dev/subsys_modem
if [ ! -c "$DEV" ]; then
    D=$(cat /sys/class/subsys/subsys_modem/dev 2>/dev/null)
    if [ -n "${D:-}" ]; then
        MAJ=${D%%:*}; MIN=${D##*:}
        mknod "$DEV" c "$MAJ" "$MIN" 2>>"$LOG" && chmod 660 "$DEV" 2>/dev/null
        log "mknod $DEV c $MAJ $MIN"
    fi
fi
MODEM_STATE=""
if [ -c "$DEV" ]; then
    exec 9<"$DEV" && log "open $DEV ok (fd9)，触发 modem 上电"
else
    log "FAIL $DEV 不存在；尝试 debugfs get"
    echo get > /sys/kernel/debug/msm_subsys/modem 2>>"$LOG"
fi
# 等 modem ONLINE
n=0
while [ "$n" -lt 60 ]; do
    for d in /sys/bus/msm_subsys/devices/*/; do
        [ "$(cat "$d/name" 2>/dev/null)" = "modem" ] && MODEM_STATE=$(cat "$d/state" 2>/dev/null)
    done
    [ "$MODEM_STATE" = "ONLINE" ] && break
    sleep 1; n=$((n+1))
done
log "modem state: ${MODEM_STATE:-?}"
dmesg 2>/dev/null | grep -iE 'Changing subsys fw_name to modem|modem: loading|MBA boot done|Brought out of reset|QMI Server Connected|wlan_pd' | tail -10 >>"$LOG" 2>&1

# ---------- 4. cnss-daemon（modem 起来后再起，BDF/MAC/校准） ----------
start_svc cnss-daemon /system/vendor/bin/cnss-daemon -n -l
sleep 3
dmesg 2>/dev/null | grep -iE 'cnss|wlfw|wlan_pd|QMI Server' | tail -20 >>"$LOG" 2>&1

# ---------- 6. 等 wlan0 ----------
n=0
while [ ! -e /sys/class/net/wlan0 ] && [ "$n" -lt 45 ]; do sleep 1; n=$((n+1)); done
if [ ! -e /sys/class/net/wlan0 ]; then
    log "FAIL: 45s 无 wlan0"
    dmesg 2>/dev/null | tail -200 >>"$LOG" 2>&1
    for f in /cache/netrec-*.log; do [ -f "$f" ] && { log "--- $f ---"; tail -80 "$f" >>"$LOG" 2>&1; }; done
    log "--- ps ---"; ps -A 2>/dev/null | grep -E "tftp|rmt|cnss|pm-|pd-mapper|wpa" >>"$LOG" 2>&1
    log "--- props ---"; getprop 2>/dev/null | grep -iE "peripheral|servreg|wlan|qmi" >>"$LOG" 2>&1
    finish 1
    log "自动重启回 Android（先清 misc 的 boot-recovery 命令，避免再进 TWRP 循环）"
    sync
    # misc 分区 offset 0 是 struct bootloader_message.command[]（"boot-recovery"）；
    # 清零前 4KB 后再 reboot，bootloader 就不会再进 recovery。
    dd if=/dev/zero of=/dev/block/bootdevice/by-name/misc bs=4096 count=1 2>>"$LOG" || log "WARN misc 清零失败"
    sync
    sleep 3
    reboot 2>>"$LOG" || setprop sys.powerctl reboot 2>>"$LOG"
    sleep 30
    exit 1
fi
log "wlan0 出现"
ifconfig wlan0 up 2>>"$LOG"

# ---------- 7. 关联开放 SSID（iw, nl80211） ----------
IW=/system/bin/iw
[ -x "$IW" ] || IW=/sbin/netrec/bin/iw
OK=0
for s in "$SSID1" "$SSID2"; do
    log "iw connect $s"
    "$IW" dev wlan0 connect -w "$s" >>"$LOG" 2>&1
    sleep 4
    "$IW" dev wlan0 link >>"$LOG" 2>&1
    if "$IW" dev wlan0 link 2>/dev/null | grep -q Connected; then OK=1; break; fi
done
[ "$OK" = "1" ] || log "WARN: iw 关联失败（继续配静态 IP 供诊断）"

# ---------- 8. 静态 IP（同一网段，无需默认路由） ----------
ifconfig wlan0 "$IP" netmask 255.255.255.0 up 2>>"$LOG"
route add default gw "$GW" 2>>"$LOG" || true
printf 'nameserver %s\n' "$GW" > /etc/resolv.conf 2>/dev/null
IP_NOW=$(ifconfig wlan0 2>/dev/null | grep -o 'inet addr:[0-9.]*' | head -1 | cut -d: -f2)
log "wlan0 IP=$IP_NOW"

# ---------- 9. adbd TCP ----------
setprop service.adb.tcp.port 5555 2>>"$LOG"
setprop persist.adb.tcp.port 5555 2>>"$LOG" 2>/dev/null || true
stop adbd 2>>"$LOG"; sleep 1; start adbd 2>>"$LOG"
sleep 2
netstat -ln 2>/dev/null | grep -q ':5555 ' && log "adbd tcp 5555 listening" || log "WARN adbd tcp 5555 not listening"

log "=== netrec v9 done, keep alive (hold subsys fd) ==="
if [ -n "${IP_NOW:-}" ]; then finish 0; else finish 1; fi
while :; do sleep 60; done
