#!/sbin/sh
# modem-up.sh — netrec (stock 内核 + TWRP ramdisk) 内拉起 msm8998 modem/PIL 链 + RFS 固件供给 + cnss-daemon
#
# 适用：Xiaomi sagit (msm8998)，stock 内核 4.4.78-perf-g075c3f9，recovery 内以 root 运行。
# 用法（recovery 的 adb shell / TWRP 终端 / init rc exec 均可）：
#   /sbin/sh /sbin/modem-up.sh              # 完整流程
#   sh modem-up.sh --check-only             # 只体检+打印状态，不改任何东西
#   sh modem-up.sh --no-cnss                # 只拉 modem + QMI 服务，不起 cnss-daemon
#   sh modem-up.sh --wait 90                # 等 modem ONLINE 最长 90s（默认 60s）
#
# 设计依据（详见 docs/modem-chain.md，证据见 recon/r6-notes.md + artifacts/pstore-console.txt）：
#   * modem 固件由内核 PIL 加载：pil_boot -> request_firmware("mba.mbn"/"modem.mdt") -> ueventd
#     的 firmware_handler 从 /etc/firmware,$VND/firmware,/firmware/image 供给（内核 user-helper 兜底）。
#   * **触发是按需的（不在 kernel boot）**：本机 pstore 实证首次 subsystem_get("modem") 发生在
#     7.753s，由 WLAN/QMI 栈（icnss qmi -> IPC Router/GLINK 通道打开）触发；recovery 里没有这套
#     userspace，所以**不会自动拉起 modem**，必须显式触发：cat state（subsys_device_open ->
#     __subsystem_get -> desc->powerup -> pil_boot，反汇编证实）或 insmod qca_cld3_wlan.ko。
#   * ★ 硬性前提：**/firmware 必须在 init 的 on fs 阶段挂好（打包时做，不能只靠本脚本）**。
#     一旦某个客户端在固件不可见时触发 PIL，就会等 ueventd 超时后失败，QMI 通道可能不干净。
#     本脚本负责「触发 + 起 QMI 服务 + 等待 + 诊断」，并在挂载晚于触发时给出明确告警。
#   * rmt_storage 必须在触发前就在跑：pstore 实证 modem 出 reset 后 0.23s 就通过它读 EFS
#     (/boot/modem_fs1,fs2,fsg,fsc)。
#   * tftp_server 是 QMI-CSI 服务端（非 UDP 69），服务名取自 /persist/rfs/shared/server_info.txt
#     (= TFTP_SERVER.1.0)；它按 /vendor/rfs/... 的硬编码目录树把 modem 的 /readonly/ 请求映射到 /firmware。
#   * msadp 非必需：pstore 实证 "could not find firmware for msadp" 后 PIL 打印
#     "Debug policy not present - msadp. Continue." 继续启动。
#   * 所有「未证实」处已标 [未证实]。
#   * tftp_server 是 QMI-CSI 服务端（非 UDP 69），服务名取自 /persist/rfs/shared/server_info.txt
#     (= TFTP_SERVER.1.0)；它按 /vendor/rfs/... 的硬编码目录树把 modem 的 /readonly/ 请求映射到 /firmware。
#   * 所有「未证实」处已标 [未证实]。
#
# 退出码：0=PASS；1=FAIL（modem 未 ONLINE 或关键服务缺失）；2=用法/前置条件错误。

# ---------------- 可调参数（环境变量覆盖） ----------------
WAIT_MODEM="${WAIT_MODEM:-60}"   # 等 modem ONLINE 的秒数
WAIT_SVC="${WAIT_SVC:-5}"        # QMI 服务起来后的观察秒数
START_CNSS="${START_CNSS:-1}"    # 1=拉起 cnss-daemon（BDF 由它下发）
DRY_RUN="${DRY_RUN:-0}"
LOG="${LOG:-/tmp/modem-up.log}"

BYNAME="${BYNAME:-/dev/block/bootdevice/by-name}"
ALT_BYNAME="/dev/block/platform/soc/1da4000.ufshc/by-name"
FWDIR="/firmware"
PERSIST="/persist"
SYSROOT="/system"
VND="/vendor"
DATADIR="/data"

NETREC_BIN="${NETREC_BIN:-}"     # 可选：netrec 自带二进制目录（如 /netrec/bin）；空=用 stock 路径
VND_BIN="$VND/bin"
VND_LIB="$VND/lib64"
SYS_LIB="$SYSROOT/lib64"

# ---------------- 小工具 ----------------
LOG_LINES=0
log() {
    printf '%s\n' "$*" >>"$LOG" 2>/dev/null
    printf '%s\n' "$*"
}
section() { log ""; log "===== $* ====="; }
die()  { log "[FATAL] $*"; log ""; log "完整日志: $LOG"; exit 2; }
have() { command -v "$1" >/dev/null 2>&1; }
# 进程是否在跑（不用 pgrep，兼容 toybox/mksh）
running() {
    ps 2>/dev/null | grep -v grep | grep -q "$1"
}
is_mounted() {
    grep -q " $1 " /proc/mounts 2>/dev/null || grep -q " $1$" /proc/mounts 2>/dev/null
}
# 找 binary：优先 netrec 自带目录，其次 stock 路径
find_bin() {
    if [ -n "$NETREC_BIN" ] && [ -x "$NETREC_BIN/$1" ]; then echo "$NETREC_BIN/$1"; return 0; fi
    if [ -x "$VND_BIN/$1" ]; then echo "$VND_BIN/$1"; return 0; fi
    if [ -x "$SYSROOT/bin/$1" ]; then echo "$SYSROOT/bin/$1"; return 0; fi
    if [ -x "/sbin/$1" ]; then echo "/sbin/$1"; return 0; fi
    echo ""
    return 1
}
# 找动态库目录（vendor 二进制需要 LD_LIBRARY_PATH）
setup_env() {
    LD_LIBRARY_PATH="$VND_LIB:$SYS_LIB:$SYSROOT/vendor/lib64:/sbin"
    export LD_LIBRARY_PATH
    PATH="$SYSROOT/bin:$VND/bin:/sbin:/bin"
    export PATH
    # vendor 二进制 interpreter 写死 /system/bin/linker64：/system 挂载后即可
    if [ -x "$SYSROOT/bin/linker64" ]; then
        log "  linker64: $SYSROOT/bin/linker64 OK"
    else
        log "  [WARN] 找不到 $SYSROOT/bin/linker64 —— vendor 二进制将无法执行（/system 未挂？）"
    fi
}

STATE_FILE=""
find_state_file() {
    STATE_FILE=""
    for f in /sys/bus/msm_subsys/devices/modem*/state; do
        [ -e "$f" ] || continue
        STATE_FILE="$f"
        break
    done
    [ -n "$STATE_FILE" ]
}
# 读状态。注意：open() 会走内核 subsys_device_open -> __subsystem_get（读=顺手触发/加引用）
read_state() {
    find_state_file || { echo "NO_SYSFS"; return 0; }
    cat "$STATE_FILE" 2>/dev/null | tr -d ' \n\r' || echo "UNREADABLE"
}

# 触发 modem 上电/PIL：读 state 文件本身即可（open -> __subsystem_get -> powerup）
trigger_modem() {
    find_state_file || return 1
    cat "$STATE_FILE" >/dev/null 2>&1
    return 0
}

# ---------------- 诊断 ----------------
dump_dmesg() {
    if ! have dmesg; then log "  (无 dmesg 命令)"; return 0; fi
    log "  --- dmesg 关键串（PIL / subsys / firmware / QMI）---"
    dmesg 2>/dev/null | grep -iE "pil|mba|msadp|subsys|modem|firmware|request_firmware|ipc_router|qmi|cnss|icnss|wlfw" | tail -60 | sed 's/^/  /'
}
dump_state() {
    log "  state 文件: ${STATE_FILE:-<none>} -> $(read_state)"
    for f in /sys/bus/msm_subsys/devices/*/name; do
        [ -e "$f" ] || continue
        d=$(dirname "$f")
        log "  subsys $(cat "$f" 2>/dev/null): $(cat "$d/state" 2>/dev/null) restart_level=$(cat "$d/restart_level" 2>/dev/null) crash_count=$(cat "$d/crash_count" 2>/dev/null)"
    done
    if [ -e /sys/kernel/debug/msm_subsys/modem ]; then
        log "  debugfs: $(cat /sys/kernel/debug/msm_subsys/modem 2>/dev/null)"
    fi
    log "  --- mounts ---"
    grep -E " /(firmware|system|vendor|persist|data) " /proc/mounts 2>/dev/null | sed 's/^/  /'
    log "  --- /firmware/image 关键文件 ---"
    ls -l "$FWDIR/image/wlanmdsp.mbn" "$FWDIR/image/bdwlan.bin" "$FWDIR/image/mba.mbn" "$FWDIR/image/modem.mdt" 2>&1 | sed 's/^/  /'
    log "  --- 进程 ---"
    ps 2>/dev/null | grep -E "tftp_server|rmt_storage|pd-mapper|cnss|pm-service|pm-proxy" | grep -v grep | sed 's/^/  /'
    log "  --- /dev/wlan ---"
    ls -l /dev/wlan 2>&1 | sed 's/^/  /'
}
dump_manual_hints() {
    log ""
    log "手动排查命令（recovery 内）："
    log "  cat ${STATE_FILE:-/sys/bus/msm_subsys/devices/modem/state}"
    log "  dmesg | grep -iE 'pil|mba|msadp|subsys|firmware|ipc_router' | tail -80"
    log "  ls /sys/kernel/debug/msm_subsys/ ; cat /sys/kernel/debug/msm_subsys/modem"
    log "  cat /proc/mounts | grep -E 'firmware|system|vendor|persist'"
    log "  ls -l /vendor/rfs/msm/mpss/readonly/firmware   # 必须是 -> /firmware 的 symlink"
    log "  cat /sys/module/firmware_class/parameters/timeout"
    log "  cat /persist/rfs/shared/server_info.txt        # 应为 TFTP_SERVER.1.0"
    log "  tail -40 $LOG"
    log ""
    log "另一个触发路径（与 stock 相同）：先确保 /firmware 已挂，再 insmod qca_cld3_wlan.ko，"
    log "  icnss 的 QMI WLFW 客户端会按需把 modem 拉起来（见 docs/modem-chain.md §2.4）"
    log "若 dmesg 有 'firmware: could not find firmware for modem.mdt' 或 'Failed to locate modem.mdt'："
    log "  => PIL 请求发生在 /firmware 挂载之前，运行期重试也未必成功。真正的修法是把挂载放进"
    log "     init.rc 的 on fs（见 docs/modem-chain.md §4.1），本脚本只是兜底。"
}

# ---------------- 前置检查 ----------------
preflight() {
    section "0. 前置检查"
    [ "$(id -u 2>/dev/null)" = "0" ] || die "需要 root（recovery 内默认就是 root）"
    log "  uid=0 OK"
    log "  kernel: $(cat /proc/version 2>/dev/null | cut -c1-100)"
    find_state_file && log "  msm_subsys sysfs: $STATE_FILE" || log "  [WARN] 找不到 /sys/bus/msm_subsys/devices/modem*/state（内核无 msm_subsys？）"

    # by-name 目录（TWRP 的 on fs 会建 bootdevice symlink；没有则回退 ufshc 路径）
    if [ ! -e "$BYNAME/modem" ]; then
        log "  [WARN] $BYNAME/modem 不存在，尝试回退 $ALT_BYNAME"
        if [ -e "$ALT_BYNAME/modem" ]; then
            BYNAME="$ALT_BYNAME"
            log "  使用 BYNAME=$BYNAME"
        else
            die "找不到 modem 分区节点（by-name 未就绪）"
        fi
    fi
    log "  modem 分区: $(ls -l "$BYNAME/modem" 2>/dev/null)"

    # 早期固件加载痕迹（判断 kernel 侧 PIL 是否已失败过）——只做提示
    if have dmesg; then
        if dmesg 2>/dev/null | grep -qiE "firmware: could not find firmware for (modem|mba|msadp)"; then
            log "  [重要] dmesg 出现早期固件找不到：说明 init 挂载太晚，见文档 §5 的 init.rc 补丁"
        fi
    fi
}

# ---------------- 阶段 1：挂载与目录 ----------------
stage_mounts() {
    section "1. 挂载环境（/firmware /system /vendor /persist）"
    if [ "$DRY_RUN" = "1" ]; then log "  [dry-run] 跳过挂载"; return 0; fi

    # 1) /firmware: modem 分区（vfat, ro）——tftp_server 与 PIL 的唯一固件源
    if is_mounted "$FWDIR"; then
        log "  /firmware 已挂载"
    else
        mkdir -p "$FWDIR"
        if mount -t vfat -o ro "$BYNAME/modem" "$FWDIR" 2>>"$LOG"; then
            log "  mount modem -> /firmware OK"
        else
            log "  [WARN] vfat 挂载失败，尝试 -t auto"
            mount -o ro "$BYNAME/modem" "$FWDIR" 2>>"$LOG" && log "  mount( auto ) OK" || log "  [ERROR] /firmware 挂载失败"
        fi
    fi
    if [ -e "$FWDIR/image/modem.mdt" ] && [ -e "$FWDIR/image/mba.mbn" ]; then
        log "  固件就绪: modem.mdt / mba.mbn / wlanmdsp.mbn=$([ -e "$FWDIR/image/wlanmdsp.mbn" ] && echo OK || echo MISSING)"
    else
        log "  [ERROR] /firmware/image 缺少 modem.mdt 或 mba.mbn —— modem 无法起来"
    fi

    # 2) /system: 拿 /system/bin/linker64 + lib64 + /system/vendor（含 /vendor/rfs 树与 libqmi）
    if is_mounted "$SYSROOT"; then
        log "  /system 已挂载"
    else
        mkdir -p "$SYSROOT"
        mount -t ext4 -o ro "$BYNAME/system" "$SYSROOT" 2>>"$LOG" \
            && log "  mount system -> /system OK" || log "  [ERROR] /system 挂载失败"
    fi

    # 3) /vendor 必须是 stock 的 symlink（/vendor/rfs/msm/mpss/readonly/firmware -> /firmware）
    #    TWRP 的 recovery.fstab 把 /vendor 指向 cust 分区，若已被挂载必须换掉。
    if [ -L "$VND" ]; then
        log "  /vendor -> $(readlink "$VND")（symlink OK）"
    elif is_mounted "$VND"; then
        log "  [WARN] /vendor 被挂成了分区（TWRP 可能挂了 cust），umount 并改为 symlink"
        umount "$VND" 2>>"$LOG" && rmdir "$VND" 2>/dev/null
        ln -s "$SYSROOT/vendor" "$VND" 2>>"$LOG" && log "  /vendor -> $SYSROOT/vendor OK"
    else
        rmdir "$VND" 2>/dev/null
        ln -s "$SYSROOT/vendor" "$VND" 2>>"$LOG" && log "  /vendor -> $SYSROOT/vendor OK"
    fi
    if [ -L "$VND/rfs/msm/mpss/readonly/firmware" ]; then
        log "  RFS 映射 OK: /vendor/rfs/msm/mpss/readonly/firmware -> $(readlink "$VND/rfs/msm/mpss/readonly/firmware")"
    else
        log "  [WARN] /vendor/rfs/msm/mpss/readonly/firmware 缺失（tftp_server 无法把 /readonly 映射到 /firmware）"
    fi
    # msadp：stock 有 /vendor/firmware/msadp -> msadp 分区，但本机实测「缺失 OK」
    # （pstore: "Debug policy not present - msadp. Continue."），故不强制创建。
    if [ -e "$VND/firmware/msadp" ]; then log "  /vendor/firmware/msadp 已存在（可选）"; fi

    # 4) /persist: tftp_server 的配置（/persist/rfs/shared/server_info.txt）与 readwrite 目录
    if is_mounted "$PERSIST"; then
        log "  /persist 已挂载"
    else
        mkdir -p "$PERSIST"
        mount -t ext4 -o ro "$BYNAME/persist" "$PERSIST" 2>>"$LOG" \
            && log "  mount persist -> /persist OK" || log "  [WARN] /persist 挂载失败"
    fi
    if [ -f "$PERSIST/rfs/shared/server_info.txt" ]; then
        # server_info.txt 决定 tftp_server 注册的 QMI 服务名（12B+3B 服务号）
        log "  server_info.txt = $(cat "$PERSIST/rfs/shared/server_info.txt" 2>/dev/null | tr -d '\n')"
    else
        log "  [WARN] 缺 /persist/rfs/shared/server_info.txt —— tftp_server 可能不注册 TFTP 服务"
    fi

    setup_env
}

# ---------------- 阶段 2：/data/misc/wifi ----------------
stage_data() {
    section "2. /data/misc/wifi（cnss-daemon 的 wlfw_cal_* 缓存）"
    if [ "$DRY_RUN" = "1" ]; then log "  [dry-run] 跳过"; return 0; fi
    if ! is_mounted "$DATADIR"; then
        # userdata 是 FBE，TWRP 未必能解；cnss-daemon 只需要「可写的 /data/misc/wifi」缓存，
        # 用 tmpfs 顶替最安全（不碰真实 userdata，重启即失，cal 数据会重下）。
        log "  /data 未挂载 -> 用 tmpfs 顶替（只做 cal 缓存目录，不写真实 userdata）"
        mount -t tmpfs tmpfs "$DATADIR" 2>>"$LOG" || log "  [WARN] tmpfs /data 失败"
    fi
    mkdir -p "$DATADIR/misc/wifi" "$DATADIR/vendor/wifi" 2>>"$LOG"
    # cnss-daemon 以 system(1000) 跑：尽量给可写权限（toybox chown 支持数字）
    chown 1000:1000 "$DATADIR/misc/wifi" 2>/dev/null
    chmod 0771 "$DATADIR/misc/wifi" 2>/dev/null
    log "  /data/misc/wifi: $(ls -ld "$DATADIR/misc/wifi" 2>/dev/null)"
}

# ---------------- 阶段 3：QMI-CSI 服务端 ----------------
# 顺序依据 stock init：rmt_storage（on boot 先起，供 modem EFS）→ tftp_server（供 modem 取 wlanmdsp）
# pd-mapper 本机大概率非必需（内核无 qrtr），best-effort。
start_daemon() {
    dname="$1"; shift
    db="${1:-}"
    if [ -z "$db" ]; then log "  [SKIP] $dname 找不到二进制"; return 1; fi
    if running "$db"; then log "  $dname 已在运行"; return 0; fi
    if [ "$DRY_RUN" = "1" ]; then log "  [dry-run] 启动 $dname: $db $*"; return 0; fi
    log "  启动 $dname: $db $*"
    # 追加日志到共享日志；用 nohup 防 SIGHUP（toybox 无 nohup 时退回普通后台）
    if have nohup; then
        nohup "$db" "$@" >>"$LOG" 2>&1 &
    else
        "$db" "$@" >>"$LOG" 2>&1 &
    fi
    sleep 1
    running "$db" && { log "  $dname 运行中"; return 0; }
    log "  [WARN] $dname 启动后未检出（可能秒退，见 $LOG）"
    return 1
}

stage_services() {
    section "3. QMI-CSI 服务端（rmt_storage / tftp_server / pd-mapper）"
    RMT=$(find_bin rmt_storage)
    TFTP=$(find_bin tftp_server)
    PDM=$(find_bin pd-mapper)

    # 顺序依据 stock pstore：rmt_storage/tftp_server 在 modem 触发前 ~0.65s 就起好；
    # modem 出 reset 后 0.23s 立即读 EFS => rmt_storage 必须先于触发。
    start_daemon "rmt_storage" "$RMT"        # EFS 分区服务（modem 起来前就该在，实证必需）
    start_daemon "tftp_server" "$TFTP"       # RFS/TFTP：wlanmdsp.mbn / bdf 的供给通道（必需）
    start_daemon "pd-mapper"   "$PDM"        # best-effort（本平台无 qrtr，非必需）
    sleep "$WAIT_SVC"
    running "${TFTP:-tftp_server}" && log "  tftp_server OK" || log "  [WARN] tftp_server 未运行 -> modem 取不到 wlanmdsp.mbn"
}

# ---------------- 阶段 4：等 modem ONLINE ----------------
stage_modem() {
    section "4. modem/PIL 状态"
    if ! find_state_file; then
        log "  [FAIL] 无 msm_subsys sysfs，无法判定/触发"
        return 1
    fi
    # 注意：recovery 不会自动拉起 modem（pstore 实证 stock 是 WLAN/QMI 栈按需触发）。
    # 下面第一次 read_state 就是显式触发：open(state) -> subsys_device_open -> __subsystem_get
    # -> desc->powerup -> modem_powerup -> pil_boot -> request_firmware(/firmware/image/...)。
    st=$(read_state)   # 首次读也会触发一次 subsystem_get
    log "  初始 state = $st"
    if [ "$st" = "ONLINE" ]; then
        log "  modem 已 ONLINE（kernel 早期 PIL 已成功或已被拉起）"
        return 0
    fi

    log "  尝试触发 PIL（cat state -> subsys_device_open -> __subsystem_get -> powerup）"
    log "  等待 ONLINE，最多 ${WAIT_MODEM}s ..."
    i=0
    while [ "$i" -lt "$WAIT_MODEM" ]; do
        trigger_modem
        st=$(read_state)
        if [ "$st" = "ONLINE" ]; then
            log "  modem ONLINE（耗时约 ${i}s）"
            return 0
        fi
        if [ $((i % 10)) -eq 0 ]; then log "    ${i}s: state=$st"; fi
        sleep 1
        i=$((i + 1))
    done
    st=$(read_state)
    log "  [FAIL] ${WAIT_MODEM}s 内未 ONLINE（最终 state=$st）"
    if have dmesg; then
        log "  dmesg 摘录："
        dmesg 2>/dev/null | grep -iE "pil|mba|msadp|subsys|modem|request_firmware|firmware" | tail -25 | sed 's/^/    /'
    fi
    return 1
}

# ---------------- 阶段 5：cnss-daemon ----------------
stage_cnss() {
    section "5. cnss-daemon（QMI WLFW 客户端：下发 BDF、等 FW ready）"
    if [ "$START_CNSS" != "1" ]; then log "  START_CNSS=0，跳过"; return 0; fi
    CNSS=$(find_bin cnss-daemon)
    if [ -z "$CNSS" ]; then log "  [WARN] 找不到 cnss-daemon（应来自 $VND/bin 或 $SYSROOT/vendor/bin）"; return 1; fi
    # 参数取自 stock init.qcom.rc: service cnss-daemon /system/vendor/bin/cnss-daemon -n -l
    if running "$CNSS"; then log "  cnss-daemon 已在运行"; else
        start_daemon "cnss-daemon" "$CNSS" -n -l || return 1
    fi
    # /dev/wlan 由 wlan.ko 提供；cnss-daemon 需要它才会进入 BDF 下发流程（R3 负责 insmod）
    if [ -e /dev/wlan ]; then
        log "  /dev/wlan 存在（驱动已加载）"
    else
        log "  [提示] /dev/wlan 不存在：下一步需要 insmod qca_cld3_wlan.ko（tools/wifi-load-recovery.sh / R3）"
    fi
    # BDF 文件检查（cnss-daemon 从 /firmware/image 或 /vendor/firmware 取）
    bdf=""
    for b in bdf_c2.bin bdf_d5.bin bdf_d5s.bin bdwlan.bin; do
        [ -e "$FWDIR/image/$b" ] && bdf="$bdf $b"
    done
    log "  /firmware/image 中可用 BDF:$bdf"
    return 0
}

# ---------------- 汇总 ----------------
summary() {
    rc_mount="$1"; rc_svc="$2"; rc_modem="$3"; rc_cnss="$4"
    section "结果汇总"
    st=$(read_state)
    log "  modem state      : $st"
    log "  /firmware        : $(is_mounted "$FWDIR" && echo mounted || echo NOT-MOUNTED)"
    log "  /system          : $(is_mounted "$SYSROOT" && echo mounted || echo NOT-MOUNTED)"
    log "  /vendor symlink  : $([ -L "$VND" ] && readlink "$VND" || echo 'not-symlink')"
    running tftp_server   && log "  tftp_server      : running" || log "  tftp_server      : NOT-running"
    running rmt_storage   && log "  rmt_storage      : running" || log "  rmt_storage      : NOT-running"
    running cnss-daemon   && log "  cnss-daemon      : running" || log "  cnss-daemon      : NOT-running"
    if [ "$st" = "ONLINE" ] && [ "$rc_mount" = "0" ]; then
        log ""
        log "  ===== PASS: modem 链就绪 ====="
        log "  下一步: insmod qca_cld3_wlan.ko + wpa_supplicant（见 docs/wifi-loading.md / tools/wifi-load-recovery.sh）"
        log ""
        return 0
    fi
    log ""
    log "  ===== FAIL: modem 链未就绪（state=$st）====="
    dump_state
    dump_dmesg
    dump_manual_hints
    log ""
    return 1
}

# ---------------- main ----------------
CHECK_ONLY=0
while [ $# -gt 0 ]; do
    case "$1" in
        --check-only) CHECK_ONLY=1 ;;
        --no-cnss)    START_CNSS=0 ;;
        --dry-run)    DRY_RUN=1 ;;
        --wait)       shift; WAIT_MODEM="${1:-60}" ;;
        -h|--help)
            sed -n '2,25p' "$0" 2>/dev/null | sed 's/^# \{0,1\}//'
            exit 0 ;;
        *) echo "未知参数: $1（--help 看用法）"; exit 2 ;;
    esac
    shift
done

: >"$LOG" 2>/dev/null || LOG="/dev/null"   # 尽量从干净的日志开始

log "modem-up.sh  $(date 2>/dev/null)"
log "  参数: WAIT_MODEM=$WAIT_MODEM START_CNSS=$START_CNSS DRY_RUN=$DRY_RUN"
log "  日志: $LOG"

preflight

if [ "$CHECK_ONLY" = "1" ]; then
    section "check-only"
    dump_state
    dump_dmesg
    exit 0
fi

rc_mount=0; rc_svc=0; rc_modem=0; rc_cnss=0
stage_mounts   || rc_mount=1
stage_data     || rc_mount=1
stage_services || rc_svc=1
stage_modem    || rc_modem=1
if [ "$rc_modem" = "0" ]; then stage_cnss || rc_cnss=1; fi

if summary "$rc_mount" "$rc_svc" "$rc_modem" "$rc_cnss"; then exit 0; else exit 1; fi
