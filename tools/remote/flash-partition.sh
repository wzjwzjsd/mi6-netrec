#!/usr/bin/env bash
# =============================================================================
# flash-partition.sh — 通过 ssh 把 recovery 里的镜像 dd 到指定分区（R15c）
#
# 设计红线（Nura recovery 已联网后从主机远程使用）：
#   * **默认 dry-run**：只做只读前置检查 + 打印将要执行的命令，绝不写设备；
#   * 只有显式 `--execute`（且终端输入确认，或 `--yes`）才真正 dd；
#   * `--dry-run` 可显式传入（默认本来就是 dry-run）；与 `--execute` 互斥，
#     同时给出按用法错误处理（rc=2），不写设备；
#   * **显式确认目标分区**：`--partition <name>` 必填；默认只允许 recovery；
#     boot/system 属关键分区，必须再加 `--allow-critical`；其余分区（misc/
#     persist/modem/cache/userdata…）**硬禁止**（脚本里有分级白名单）；
#   * 写前检查：镜像大小 ≤ 分区大小、镜像 md5 == --expected-md5（或设备上的
#     `<image>.md5` 边车）、镜像类型正确（recovery/boot 必须是 ANDROID! bootimg，
#     system 必须是 raw ext4；sparse 镜像拒绝）；
#   * 写前建立/验证回滚源：recovery 用 stock recovery 备份；boot/system 用
#     「主机全分区备份」或设备侧备份，且默认要求当前分区 md5 == 备份 md5
#     （证明备份就是当前状态的 undo 点；大分区可 --allow-stale-backup 跳过读取）；
#   * 写后**回读 md5**（设备本地 dd | md5sum，只回传 32 字节）比对镜像 md5；
#   * 失败/校验不一致 → 打印**可直接复制的回滚命令**；`--auto-rollback` 可用
#     设备侧备份自动回滚（仅当回滚源在设备上 /cache）；
#   * 全程日志落 artifacts/remote-flash-*.log；设备侧写 /cache/images/
#     flash-history.log 审计（best-effort）。
#
# 两种刷写方式：
#   A) 设备驻留（默认）：镜像先 put-file.sh 到 /cache/images/，再设备内 dd。
#      适合 recovery/boot（64 MiB）以及任何 ≤ /cache 可用空间的镜像。
#   B) `--stream`：主机文件经 ssh 管道直接 dd 到分区（不经 /cache）。
#      唯一能刷 5 GiB system.img 的方式（/cache 只有 256 MiB），失败回滚也用
#      同一条命令反向流式写回。
#
# 用法：
#   ./tools/remote/flash-partition.sh --partition recovery --image artifacts/nura/netrec-nura.img
#   ./tools/remote/flash-partition.sh --partition recovery --image /cache/images/netrec-nura.img --dry-run
#   ./tools/remote/flash-partition.sh --partition recovery --image artifacts/nura/netrec-nura.img --execute
#   ./tools/remote/flash-partition.sh --partition boot  --image boot-new.img --allow-critical --execute --yes
#   ./tools/remote/flash-partition.sh --partition system --stream --image /path/system.img --allow-critical --execute --yes
#   ./tools/remote/flash-partition.sh --partition recovery --print-rollback
#
# 退出码：0 成功/dry-run 通过；1 前置检查失败（未写）；2 用法；3 已尝试写但
#         校验失败/状态不明；4 用户取消；5 自动回滚后结束。
# =============================================================================
set -uo pipefail

RC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=remote-common.sh
. "$RC_DIR/remote-common.sh"

usage() {
    # 打印文件头注释（到第二条分隔线为止），不把代码行混进 --help
    awk 'NR==1{next} /^# =====/{c++; if(c==1){next} exit} {sub(/^# ?/,""); print}' "${BASH_SOURCE[0]}"
    exit 2
}

IMAGE=""
PARTITION=""
EXPECTED_MD5=""
STREAM=0
NO_UPLOAD=0
EXECUTE=0
DRY_RUN_FLAG=0
ASSUME_YES=0
ALLOW_CRITICAL=0
ALLOW_ANY_IMAGE=0
FORCE_IMAGE=0
BACKUP_DEV=""          # 设备侧回滚源；未显式指定时按分区取默认（见下）
BACKUP_DEV_SET=0
BACKUP_HOST=""
BACKUP_MD5=""
ALLOW_STALE_BACKUP=0
ALLOW_NO_BACKUP=0
PRECHECK_READ="auto"     # auto|yes|no
AUTO_ROLLBACK=0
PRINT_ROLLBACK=0
IMG_TYPE="auto"

while [ $# -gt 0 ]; do
    case "$1" in
        --image)            IMAGE="${2:?--image 需要路径}"; shift 2 ;;
        --partition)        PARTITION="${2:?--partition 需要分区名}"; shift 2 ;;
        --expected-md5)     EXPECTED_MD5="${2:?--expected-md5 需要 32 位 md5}"; shift 2 ;;
        --stream)           STREAM=1; shift ;;
        --no-upload)        NO_UPLOAD=1; shift ;;
        --execute)          EXECUTE=1; shift ;;
        --dry-run)          DRY_RUN_FLAG=1; shift ;;
        --yes)              ASSUME_YES=1; shift ;;
        --allow-critical)   ALLOW_CRITICAL=1; shift ;;
        --allow-any-image)  ALLOW_ANY_IMAGE=1; shift ;;
        --force-image)      FORCE_IMAGE=1; shift ;;
        --img-type)         IMG_TYPE="${2:?}"; shift 2 ;;
        --backup-dev)       BACKUP_DEV="${2:?}"; BACKUP_DEV_SET=1; shift 2 ;;
        --backup-host)      BACKUP_HOST="${2:?}"; shift 2 ;;
        --backup-md5)       BACKUP_MD5="${2:?}"; shift 2 ;;
        --allow-stale-backup) ALLOW_STALE_BACKUP=1; shift ;;
        --allow-no-backup)  ALLOW_NO_BACKUP=1; shift ;;
        --precheck-read)    PRECHECK_READ="yes"; shift ;;
        --no-precheck-read) PRECHECK_READ="no"; shift ;;
        --auto-rollback)    AUTO_ROLLBACK=1; shift ;;
        --print-rollback)   PRINT_ROLLBACK=1; shift ;;
        --host)             REMOTE_HOST="${2:?}"; shift 2 ;;
        --port)             REMOTE_PORT="${2:?}"; shift 2 ;;
        --user)             REMOTE_USER="${2:?}"; shift 2 ;;
        --key)              SSH_KEY="${2:?}"; shift 2 ;;
        -h|--help)          usage ;;
        *) rc_say "未知参数: $1"; usage ;;
    esac
done

if [ "$DRY_RUN_FLAG" = "1" ] && [ "$EXECUTE" = "1" ]; then
    rc_say "错误：--dry-run 与 --execute 互斥（默认即 dry-run；--execute 才写设备），请二选一"
    usage
fi
if [ "$EXECUTE" = "1" ]; then DRY_RUN=0; else DRY_RUN=1; fi

# 设备侧回滚源默认路径：recovery 用 /cache/recovery-orig.img；其它分区用
# /cache/backup-<part>.img（由用户/本工具备份产生，boot 64 MiB 可以放下）。
if [ "$BACKUP_DEV_SET" != "1" ]; then
    case "$PARTITION" in
        recovery) BACKUP_DEV="$R_CACHE/recovery-orig.img" ;;
        *)        BACKUP_DEV="$R_CACHE/backup-$PARTITION.img" ;;
    esac
fi

rc_init_log flash-partition "$([ "$DRY_RUN" = "1" ] && echo dryrun || echo execute)"
[ "$DRY_RUN" = "1" ] && rc_warn "DRY-RUN 模式：只做只读检查，不写任何分区（--execute 才写）"
[ "$EXECUTE" = "1" ] && rc_warn "EXECUTE 模式：将对设备分区执行 dd 写入！"

# ===========================================================================
# 1. 参数与目标分区安全门
# ===========================================================================
rc_step "1/8 目标分区安全门"
if [ "$PRINT_ROLLBACK" != "1" ] && [ -z "$IMAGE" ]; then
    rc_die "缺少 --image（或 --print-rollback）" 2
fi
[ -n "$PARTITION" ] || rc_die "缺少 --partition：本工具**要求显式指定**目标分区（recovery/boot/system）" 2

META="$(rc_part_meta "$PARTITION" 2>/dev/null || true)"
if [ -z "$META" ]; then
    rc_bad "未知识别的分区名: $PARTITION"
    rc_info "可写: $RC_SAFE_PARTS（默认）  $RC_CRITICAL_PARTS（需 --allow-critical）"
    rc_die "拒绝：分区名不在白名单内（这是硬保护）" 1
fi
set -- $META
P_ANCHOR="$1"; P_INDEX="$2"; P_SECTORS="$3"
P_SIZE=$((P_SECTORS * 512))
TIER="$(rc_part_tier "$PARTITION" || true)"

if [ -z "$TIER" ]; then
    rc_bad "分区 '$PARTITION' 属于禁写分区（$P_SIZE B）"
    case "$PARTITION" in
        misc)     rc_info "原因：Android BCB 启动控制块。写坏 → 设备可能反复进 recovery/无法启动，且无 USB/fastboot 可救。" ;;
        persist)  rc_info "原因：传感器校准/DRM/指纹等出厂数据，丢了不可重建。" ;;
        modem|cust) rc_info "原因：基带/运营商固件，写坏可能永久失去移动网络（且可能影响 WLAN 固件加载链）。" ;;
        cache)    rc_info "原因：recovery 当前把 cache 挂载为 /cache（镜像/日志/边车都在里面），dd 会破坏挂载与自身数据。" ;;
        userdata) rc_info "原因：用户数据 112 GiB，本工具不做数据分区操作（且 recovery 未挂载它）。" ;;
    esac
    rc_die "拒绝写入 $PARTITION（本工具不接受此目标，任何参数组合都不行）" 1
fi
if [ "$TIER" = "critical" ] && [ "$ALLOW_CRITICAL" != "1" ]; then
    rc_bad "分区 '$PARTITION' 是关键分区（boot/system），必须显式加 --allow-critical"
    rc_info "关键分区被写坏后：Android 无法正常启动，只能用 recovery 槽（本通道）回滚；"
    rc_info "而 recovery 槽是我们唯一的远程入口，请确认已理解风险再继续。"
    rc_die "拒绝：缺少 --allow-critical" 1
fi
rc_ok "目标分区 $PARTITION（tier=$TIER，$P_SIZE B = $(rc_hsize "$P_SIZE")）"

# ===========================================================================
# 2. 连接 recovery + 能力
# ===========================================================================
rc_step "2/8 连接 recovery"
rc_connect || rc_die "连接 recovery 失败（未写任何分区）" 1
rc_print_remote_info
rc_feat md5sum || rc_die "设备侧缺少 md5sum（完整性校验无法进行）" 1
rc_feat dd || rc_die "设备侧缺少 dd" 1
if ! rc_feat blockdev; then
    rc_warn "设备侧没有 blockdev（将只用 sync 落盘，可靠性略降）"
fi
if ! rc_feat sha256sum; then
    rc_info "设备侧无 sha256sum（只用 md5 即可）"
fi

# ===========================================================================
# 3. 分区发现（不假设 LUN 字母）+ 目标校验
# ===========================================================================
rc_step "3/8 分区发现与目标校验"
if ! rc_discover; then
    rc_bad "分区发现失败: $RC_DISCOVER_ERR"
    rc_info "排障：ssh 进去看 'ls /sys/class/block'、'cat /proc/mounts'、'netrec-ctl status'"
    rc_info "逃生口：NETREC_DEV_${PARTITION^^}=/dev/sdXN 强制指定（仍会校验尺寸与冲突/重叠）"
    rc_die "拒绝写入：目标分区未能安全识别（未写任何分区）" 1
fi
TARGET_DEV="${RC_TGT_DEV[$PARTITION]:-}"
if [ -z "$TARGET_DEV" ]; then
    rc_bad "未在设备上找到 $PARTITION 分区"
    rc_print_targets
    rc_info "逃生口：NETREC_DEV_${PARTITION^^}=/dev/sdXN（仍会校验尺寸与冲突/重叠）"
    rc_die "拒绝写入：未找到目标分区 $PARTITION（未写任何分区）" 1
fi
ACT_SECTORS="${RC_PART_SECTORS["${TARGET_DEV#/dev/}"]:-0}"
ACT_SIZE=$((ACT_SECTORS * 512))
rc_ok "目标设备 $TARGET_DEV（发现尺寸 $ACT_SIZE B）"
if [ "$ACT_SIZE" != "$P_SIZE" ]; then
    rc_bad "分区尺寸与预期不符：设备 $ACT_SIZE B ≠ 表 $P_SIZE B → 拒绝写入（防止写错设备）"
    rc_die "拒绝写入：分区尺寸与预期不符（未写任何分区）" 1
fi
if rc_part_mounted "$TARGET_DEV"; then
    rc_bad "目标分区当前已挂载（${RC_MOUNTS[$TARGET_DEV]:-?}），拒绝在线写挂载中的分区"
    rc_die "拒绝写入：目标分区已挂载（未写任何分区）" 1
fi
rc_ok "尺寸校验通过、目标未挂载"
if [ "$TIER" = "critical" ] && [ -n "${RC_TGT_DEV[recovery]:-}" ] && [ "${RC_TGT_DEV[recovery]}" = "$TARGET_DEV" ]; then
    rc_die "内部错误：recovery 设备与关键分区相同，终止（未写任何分区）" 1
fi

# ===========================================================================
# 4. 镜像来源、大小、md5、类型、expected-md5
# ===========================================================================
if [ "$PRINT_ROLLBACK" != "1" ]; then
rc_step "4/8 镜像检查"
DEVICE_IMAGE=""      # 设备侧镜像路径（设备驻留模式）
HOST_IMAGE=""        # 主机侧镜像路径
IMG_SIZE=0; IMG_MD5=""

host_od_hex() { # $1=file $2=skip $3=count -> hex string
    dd if="$1" bs=1 skip="$2" count="$3" 2>/dev/null | od -An -tx1 | tr -d ' \n'
}

classify_hex() { # HEAD8 EXT4 HEX4 -> kind
    local head8="$1" ext4="$2" head4="$3"
    if [ "$head8" = "414e44524f494421" ]; then echo bootimg
    elif [ "$ext4" = "53ef" ]; then echo ext4
    elif [ "$head4" = "3aff26ed" ]; then echo sparse
    else echo unknown; fi
}

if [ "$STREAM" = "1" ]; then
    [ -f "$IMAGE" ] || rc_die "--stream 需要主机文件: $IMAGE" 1
    HOST_IMAGE="$(realpath -- "$IMAGE")"
    IMG_SIZE="$(rc_host_size "$HOST_IMAGE")"
    IMG_MD5="$(rc_host_md5 "$HOST_IMAGE")"
    IMG_KIND="$(classify_hex "$(host_od_hex "$HOST_IMAGE" 0 8)" "$(host_od_hex "$HOST_IMAGE" 1080 2)" "$(host_od_hex "$HOST_IMAGE" 0 4)")"
    rc_ok "流式来源（主机文件）$HOST_IMAGE"
else
    if [ -f "$IMAGE" ]; then
        HOST_IMAGE="$(realpath -- "$IMAGE")"
        IMG_SIZE="$(rc_host_size "$HOST_IMAGE")"
        IMG_MD5="$(rc_host_md5 "$HOST_IMAGE")"
        IMG_KIND="$(classify_hex "$(host_od_hex "$HOST_IMAGE" 0 8)" "$(host_od_hex "$HOST_IMAGE" 1080 2)" "$(host_od_hex "$HOST_IMAGE" 0 4)")"
        DEVICE_IMAGE="$R_IMAGES/$(basename -- "$HOST_IMAGE")"
        rc_ok "镜像来源（主机文件）$HOST_IMAGE → 设备 $DEVICE_IMAGE"
    elif [ "${IMAGE#/}" != "$IMAGE" ]; then
        DEVICE_IMAGE="$IMAGE"
        rc_ok "镜像来源（设备文件）$DEVICE_IMAGE"
    else
        rc_die "镜像不存在：既不是主机文件也不是设备绝对路径: $IMAGE" 1
    fi
    # 设备镜像路径白名单：防止 --image /dev/zero 之类
    if [ "$ALLOW_ANY_IMAGE" != "1" ]; then
        case "$DEVICE_IMAGE" in
            /cache/*|/images/*|/tmp/*|/root/*) ;;
            *) rc_die "设备镜像路径不在白名单（/cache /images /tmp /root）内（或加 --allow-any-image）: $DEVICE_IMAGE" 1 ;;
        esac
    fi
    if [ "$IMG_SIZE" = "0" ]; then
        # 设备驻留模式：向设备查大小/md5/类型
        rc_remote_stat "$DEVICE_IMAGE" || rc_die "设备上找不到镜像: $DEVICE_IMAGE" 1
        [ "$RC_ST_ISREG" = "1" ] || rc_die "设备镜像不是普通文件: $DEVICE_IMAGE" 1
        IMG_SIZE="$RC_ST_SIZE"
        rc_remote_md5 "$DEVICE_IMAGE" || rc_die "设备侧镜像 md5 计算失败: $DEVICE_IMAGE" 1
        IMG_MD5="$RC_MD5"
        IMG_KIND="$(rc_send_script P="$(rc_sq "$DEVICE_IMAGE")" <<'EOS' 2>/dev/null
#NETREC_RC=imgtype v1
PATH=/bin:/sbin:/usr/bin:/usr/sbin; export PATH
P=@P@
H=$(dd if="$P" bs=1 count=8 2>/dev/null | od -An -tx1 | tr -d ' \n')
E=$(dd if="$P" bs=1 skip=1080 count=2 2>/dev/null | od -An -tx1 | tr -d ' \n')
S=$(dd if="$P" bs=1 count=4 2>/dev/null | od -An -tx1 | tr -d ' \n')
echo "HEAD8=$H"
echo "EXT4=$E"
echo "HEAD4=$S"
EOS
)"
        H8=""; E4=""; S4=""
        while IFS='=' read -r k v; do
            case "$k" in HEAD8) H8="$v";; EXT4) E4="$v";; HEAD4) S4="$v";; esac
        done <<<"$IMG_KIND"
        IMG_KIND="$(classify_hex "$H8" "$E4" "$S4")"
        rc_ok "设备镜像：$(rc_hsize "$IMG_SIZE")，md5=$IMG_MD5"
    fi
fi

[ "${IMG_SIZE:-0}" -gt 0 ] || rc_die "镜像大小 0，拒绝" 1
[ "$IMG_SIZE" -le "$P_SIZE" ] || rc_die "镜像 ${IMG_SIZE} B > 分区 ${P_SIZE} B，放不下，拒绝写入" 1
rc_ok "镜像大小 $(rc_hsize "$IMG_SIZE") ≤ 分区 $(rc_hsize "$P_SIZE")（余 $(rc_hsize $((P_SIZE - IMG_SIZE)))）"
[ "$IMG_SIZE" = "$P_SIZE" ] || rc_info "注意：镜像小于分区，只覆盖前 ${IMG_SIZE} B（与原镜像尾部保持一致才建议这样刷）"
if [ "$((IMG_SIZE % 4096))" != "0" ]; then
    rc_warn "镜像大小不是 4 KiB 对齐（回读时按精确字节数截断比对，OK）"
fi

# 镜像类型门（防止把 zip/sparse/错误文件 dd 进分区）
WANT_KIND=auto
case "$PARTITION" in
    recovery|boot) WANT_KIND=bootimg ;;
    system)        WANT_KIND=ext4 ;;
esac
[ "$IMG_TYPE" != "auto" ] && WANT_KIND="$IMG_TYPE"
if [ "$IMG_KIND" = "sparse" ]; then
    if [ "$FORCE_IMAGE" = "1" ]; then
        rc_warn "镜像是 Android sparse 格式（--force-image 已放行；直接 dd 通常不可用）"
    else
        rc_bad "镜像是 Android sparse 格式，不能直接 dd（需先 simg2img 转 raw）"
        rc_info "  simg2img system.sparse.img system.raw.img  # 再 --stream 刷 raw"
        rc_die "拒绝写入：sparse 镜像需先转换为 raw（未写任何分区）" 1
    fi
fi
if [ "$WANT_KIND" != "any" ] && [ "$IMG_KIND" != "$WANT_KIND" ]; then
    if [ "$FORCE_IMAGE" = "1" ]; then
        rc_warn "镜像类型 $IMG_KIND ≠ 期望 $WANT_KIND（--force-image 已放行）"
    else
        rc_bad "镜像类型 $IMG_KIND ≠ 期望 $WANT_KIND（分区 $PARTITION）"
        case "$WANT_KIND" in
            bootimg) rc_info "recovery/boot 必须是 Android bootimg（文件头 'ANDROID!'）；zip/raw 都不行" ;;
            ext4)    rc_info "system 必须是 raw ext4 镜像（magic 53ef）；sparse 需 simg2img 转换" ;;
        esac
        rc_info "确认无误可加 --force-image 跳过此检查"
        rc_die "拒绝写入：镜像类型不符（未写任何分区）" 1
    fi
fi
[ "$WANT_KIND" != "any" ] && rc_ok "镜像类型 $IMG_KIND 符合 $PARTITION 要求"

# expected md5（execute 必需；dry-run 缺失只告警）
if [ -z "$EXPECTED_MD5" ] && [ "$STREAM" != "1" ]; then
    if rc_remote_stat "$DEVICE_IMAGE.md5" 2>/dev/null; then
        SC_MD5="$(rc_send_script P="$(rc_sq "$DEVICE_IMAGE.md5")" <<'EOS' 2>/dev/null
#NETREC_RC=firstline v1
PATH=/bin:/sbin:/usr/bin:/usr/sbin; export PATH
P=@P@
head -n 1 "$P" 2>/dev/null | cut -d' ' -f1
EOS
)"
        SC_MD5="${SC_MD5%%$'\r'*}"
        case "$SC_MD5" in
            [0-9a-f][0-9a-f][0-9a-f][0-9a-f]*) EXPECTED_MD5="$SC_MD5"; rc_ok "从边车读取 expected-md5: $EXPECTED_MD5" ;;
        esac
    fi
fi
if [ -z "$EXPECTED_MD5" ]; then
    if [ "$STREAM" = "1" ]; then
        EXPECTED_MD5="$IMG_MD5"   # 流式来源就是主机文件本身
        rc_ok "expected-md5 取源文件 md5: $EXPECTED_MD5"
    elif [ "$DRY_RUN" = "1" ]; then
        rc_warn "没有 --expected-md5 / 边车 .md5 —— execute 前必须提供（写前 md5 是硬要求）"
    else
        rc_bad "execute 必须提供 --expected-md5 或设备侧 $DEVICE_IMAGE.md5 边车"
        rc_info "put-file.sh 成功后会写边车；也可手工: echo '<md5>  <file>' > /cache/images/x.img.md5"
        rc_die "拒绝写入：execute 缺少 expected-md5（未写任何分区）" 1
    fi
fi
if [ -n "$EXPECTED_MD5" ]; then
    case "$EXPECTED_MD5" in
        *[!0-9a-f]*) rc_die "--expected-md5 不是合法小写 hex: $EXPECTED_MD5" 2 ;;
    esac
    [ "${#EXPECTED_MD5}" = "32" ] || rc_die "--expected-md5 长度不是 32: $EXPECTED_MD5" 2
    if [ "$EXPECTED_MD5" != "$IMG_MD5" ]; then
        rc_bad "镜像 md5 与 expected 不一致：实际 $IMG_MD5 / 期望 $EXPECTED_MD5"
        rc_die "拒绝写入（先确认镜像/边车是否对应当前文件）" 1
    fi
    rc_ok "写前 md5 校验通过：$IMG_MD5 == expected"
fi

else
    rc_info "--print-rollback：跳过镜像检查（只打印回滚命令）"
fi

# ===========================================================================
# 5. 回滚源 / undo 点
# ===========================================================================
rc_step "5/8 回滚源检查"
DEV_BACKUP=""           # 设备侧备份路径
DEV_BACKUP_MD5=""
DEV_BACKUP_SIZE=0
HOST_BACKUP=""          # 主机备份路径
HOST_BACKUP_MD5=""
HOST_BACKUP_SIZE=0
BACKUP_BAD=0            # 1 = 发现回滚源但尺寸/清单 md5 校验失败（拒绝写入）

if rc_remote_stat "$BACKUP_DEV" 2>/dev/null && [ "$RC_ST_ISREG" = "1" ]; then
    DEV_BACKUP="$BACKUP_DEV"
    DEV_BACKUP_SIZE="$RC_ST_SIZE"
    if [ "$DEV_BACKUP_SIZE" != "$P_SIZE" ]; then
        rc_bad "设备回滚源尺寸不符：$DEV_BACKUP = $DEV_BACKUP_SIZE B ≠ 分区 $P_SIZE B（备份截断/文件错误，不能作为回滚源）"
        DEV_BACKUP=""; DEV_BACKUP_SIZE=0
        BACKUP_BAD=1
    else
        if rc_remote_md5 "$DEV_BACKUP"; then DEV_BACKUP_MD5="$RC_MD5"; fi
        rc_ok "设备侧回滚源 $DEV_BACKUP（$(rc_hsize "$DEV_BACKUP_SIZE")${DEV_BACKUP_MD5:+, md5=$DEV_BACKUP_MD5}）"
    fi
fi
BACKUP_HOST_EXPLICIT=0
if [ -n "$BACKUP_HOST" ]; then
    [ -f "$BACKUP_HOST" ] || rc_die "--backup-host 不存在: $BACKUP_HOST" 1
    HOST_BACKUP="$BACKUP_HOST"
    BACKUP_HOST_EXPLICIT=1
else
    HOST_BACKUP="$(rc_backup_host_file "$PARTITION" || true)"
fi
if [ -n "$HOST_BACKUP" ]; then
    if [ -f "$HOST_BACKUP" ]; then
        HOST_BACKUP_SIZE="$(rc_host_size "$HOST_BACKUP")"
        if [ "$HOST_BACKUP_SIZE" != "$P_SIZE" ]; then
            rc_bad "主机回滚源尺寸不符：$HOST_BACKUP = ${HOST_BACKUP_SIZE:-?} B ≠ 分区 $P_SIZE B（备份截断/文件错误，不能作为回滚源）"
            HOST_BACKUP=""; HOST_BACKUP_SIZE=0; HOST_BACKUP_MD5=""
            BACKUP_BAD=1
        elif [ "$BACKUP_HOST_EXPLICIT" = "1" ]; then
            # 显式 --backup-host：以文件实际内容 md5 为准
            HOST_BACKUP_MD5="$(rc_host_md5 "$HOST_BACKUP")"
        else
            HOST_BACKUP_MD5="$(rc_backup_md5 "$PARTITION" 2>/dev/null || true)"
            if [ -z "$HOST_BACKUP_MD5" ]; then
                HOST_BACKUP_MD5="$(rc_host_md5 "$HOST_BACKUP")"
            elif [ "$P_SIZE" -le 134217728 ]; then
                # 小备份（<=128 MiB）直接复核文件实际 md5，防止“清单正确但文件损坏/截断”
                ACT_HOST_MD5="$(rc_host_md5 "$HOST_BACKUP")"
                if [ "$ACT_HOST_MD5" != "$HOST_BACKUP_MD5" ]; then
                    rc_bad "主机回滚源 md5 与清单不一致：文件 $ACT_HOST_MD5 ≠ 清单 $HOST_BACKUP_MD5（备份损坏/清单过期）"
                    HOST_BACKUP=""; HOST_BACKUP_SIZE=0; HOST_BACKUP_MD5=""
                    BACKUP_BAD=1
                fi
            else
                rc_info "主机备份 $(rc_hsize "$P_SIZE") 较大，跳过全量 md5 复核（清单 md5 用于回滚 --expected-md5）"
            fi
        fi
        if [ -n "$HOST_BACKUP" ]; then
            rc_ok "主机备份 $HOST_BACKUP（$(rc_hsize "$HOST_BACKUP_SIZE")${HOST_BACKUP_MD5:+, md5=$HOST_BACKUP_MD5}）"
        fi
    else
        rc_warn "主机备份路径不存在: $HOST_BACKUP"
        HOST_BACKUP=""
    fi
fi
if [ "$BACKUP_BAD" = "1" ]; then
    rc_die "回滚源尺寸/md5 校验失败：拒绝写入（备份必须与分区 $P_SIZE B 等大且内容可校验，否则回滚可能半写）" 1
fi
[ -n "$BACKUP_MD5" ] && rc_ok "显式回滚 md5: $BACKUP_MD5（来源未校验，仅记录）"

if [ -z "$DEV_BACKUP" ] && [ -z "$HOST_BACKUP" ] && [ -z "$BACKUP_MD5" ]; then
    if [ "$ALLOW_NO_BACKUP" = "1" ]; then
        rc_warn "--allow-no-backup：没有回滚源，失败将只能人工处理（风险自负）"
    else
        rc_bad "没有任何回滚源（设备 $BACKUP_DEV / 主机 $HOST_BACKUP_DIR/$PARTITION.img 都不存在）"
        rc_info "恢复手段：确认主机全分区备份挂载在 $MI6_BACKUP_DIR；或用 --backup-host 指定；"
        rc_info "recovery 场景至少先在 Android 侧用 tools/recover-orig.sh 确保 stock recovery 备份在设备/主机上。"
        rc_die "拒绝写入（没有回滚方案的刷写不可接受；--allow-no-backup 可强行跳过）" 1
    fi
fi

# 关键分区的 undo 点验证：备份必须等于当前分区内容
NEED_PRECHECK=0
if [ "$TIER" = "critical" ]; then
    case "$PRECHECK_READ" in
        yes) NEED_PRECHECK=1 ;;
        no)  NEED_PRECHECK=0 ;;
        auto) if [ "$P_SIZE" -le 536870912 ]; then NEED_PRECHECK=1; else
                  rc_warn "分区 $(rc_hsize "$P_SIZE") 较大，默认跳过全量预读（--precheck-read 可强制）"
              fi ;;
    esac
    if [ "$NEED_PRECHECK" = "1" ]; then
        rc_info "读取当前分区内容 md5（$(rc_hsize "$P_SIZE")，设备本地读，只回传 32B）..."
        if [ "$DRY_RUN" = "1" ]; then
            rc_info "dry-run：execute 时才会真正读取并比对"
        else
            if rc_remote_readback_md5 "$TARGET_DEV" "$P_SIZE"; then
                CUR_MD5="$RC_RB_MD5"
                rc_info "当前分区 md5: $CUR_MD5"
                if [ -n "$DEV_BACKUP_MD5" ] && [ "$CUR_MD5" = "$DEV_BACKUP_MD5" ]; then
                    rc_ok "设备备份 == 当前分区（undo 点成立）"
                elif [ -n "$HOST_BACKUP_MD5" ] && [ "$CUR_MD5" = "$HOST_BACKUP_MD5" ]; then
                    rc_ok "主机备份 == 当前分区（undo 点成立）"
                else
                    if [ "$ALLOW_STALE_BACKUP" = "1" ]; then
                        rc_warn "备份 md5 与当前分区不一致（--allow-stale-backup：回滚将恢复备份时的旧状态）"
                    else
                        rc_bad "备份与当前分区内容不一致，无法保证回滚到写前状态"
                        rc_info "备份 md5: ${DEV_BACKUP_MD5:-${HOST_BACKUP_MD5:-?}} / 当前: $CUR_MD5"
                        rc_die "拒绝写入（如确认要覆盖旧状态，加 --allow-stale-backup）" 1
                    fi
                fi
            else
                if [ "$ALLOW_STALE_BACKUP" = "1" ]; then
                    rc_warn "预读当前分区失败（--allow-stale-backup 已放行）"
                else
                    rc_die "预读当前分区 md5 失败；如接受非精确 undo 点请加 --allow-stale-backup" 1
                fi
            fi
        fi
    else
        if [ "$ALLOW_STALE_BACKUP" != "1" ]; then
            rc_bad "关键分区默认要求「备份==当前内容」的精确 undo 点，但大分区预读被跳过"
            rc_info "  --precheck-read       执行全量预读（$(rc_hsize "$P_SIZE")，耗时几分钟）"
            rc_info "  --allow-stale-backup  接受备份是旧版本（回滚只回到备份状态）"
            rc_die "拒绝写入（缺少 undo 点保证）" 1
        fi
        rc_warn "跳过 undo 点预读（--allow-stale-backup）"
    fi
elif [ "$PARTITION" = "recovery" ]; then
    # recovery：回滚语义 = 回 stock recovery（当前 recovery 可能已被我们改过，不要求一致）
    if [ "$DRY_RUN" != "1" ]; then
        if rc_remote_readback_md5 "$TARGET_DEV" "$P_SIZE"; then
            rc_info "当前 recovery 分区 md5: $RC_RB_MD5$( [ -n "$DEV_BACKUP_MD5" ] && [ "$RC_RB_MD5" = "$DEV_BACKUP_MD5" ] && echo '（== 设备备份，当前就是 stock）' )"
        else
            rc_warn "当前 recovery 分区 md5 读取失败（不影响回滚源；继续）"
        fi
    fi
    if [ -z "$DEV_BACKUP" ] && [ -z "$HOST_BACKUP" ]; then
        rc_die "recovery 回滚源缺失，拒绝" 1
    fi
fi

# ===========================================================================
# 6. 计划打印 + dry-run 结束
# ===========================================================================
rc_step "6/8 刷写计划"
rc_info "目标   : $PARTITION = $TARGET_DEV（$P_SIZE B，tier=$TIER）"
if [ "$PRINT_ROLLBACK" != "1" ]; then
    if [ "$STREAM" = "1" ]; then
        rc_info "方式   : --stream 主机直写（设备不落盘到 /cache）"
        rc_info "镜像   : $HOST_IMAGE（$(rc_hsize "$IMG_SIZE")，$IMG_KIND，md5=$IMG_MD5）"
    else
        rc_info "方式   : 设备驻留 dd"
        rc_info "镜像   : $DEVICE_IMAGE（$(rc_hsize "$IMG_SIZE")，$IMG_KIND，md5=$IMG_MD5）"
        [ -n "$HOST_IMAGE" ] && rc_info "         主机副本 $HOST_IMAGE"
    fi
fi
if [ -n "$DEV_BACKUP" ]; then rc_info "回滚源 : 设备 $DEV_BACKUP${DEV_BACKUP_MD5:+（md5=$DEV_BACKUP_MD5）}"; fi
if [ -n "$HOST_BACKUP" ]; then rc_info "回滚源 : 主机 $HOST_BACKUP${HOST_BACKUP_MD5:+（md5=$HOST_BACKUP_MD5）}"; fi
[ -n "$BACKUP_MD5" ] && [ -z "$DEV_BACKUP_MD5" ] && [ -z "$HOST_BACKUP_MD5" ] && rc_info "回滚源 : md5=$BACKUP_MD5（来源未验证）"

ROLLBACK_HINT=""
build_rollback_hint() {
    local lines
    lines="$(
        echo "--- 回滚命令（复制执行）---"
        if [ -n "$DEV_BACKUP" ] && [ -n "$DEV_BACKUP_MD5" ]; then
            printf '  %s/tools/remote/flash-partition.sh --image %s --partition %s --expected-md5 %s%s --execute --yes\n' \
                "$ROOT_DIR" "$DEV_BACKUP" "$PARTITION" "$DEV_BACKUP_MD5" \
                "$([ "$TIER" = "critical" ] && echo " --allow-critical --allow-stale-backup")"
        fi
        if [ -n "$HOST_BACKUP" ] && [ -n "$HOST_BACKUP_MD5" ]; then
            printf '  %s/tools/remote/flash-partition.sh --stream --image %s --partition %s --expected-md5 %s%s --execute --yes\n' \
                "$ROOT_DIR" "$HOST_BACKUP" "$PARTITION" "$HOST_BACKUP_MD5" \
                "$([ "$TIER" = "critical" ] && echo " --allow-critical --allow-stale-backup")"
        fi
        if [ "$TIER" = "critical" ]; then
            printf '  # 注：关键分区回滚时当前内容已经是坏的，故 --allow-stale-backup 是预期参数（跳过 undo 点比对）\n'
        fi

        if [ -z "$DEV_BACKUP" ] && [ -z "$HOST_BACKUP" ] && [ -z "$BACKUP_MD5" ]; then
            printf '  # (未发现任何回滚源！先补备份再做任何写操作)\n'
        fi
        printf '  # 也可以借助设备 GUI 的 netrec-ctl.sh rollback-start（设备侧备份：/cache/recovery-orig.img）\n'
        if [ "$PARTITION" = "recovery" ]; then
            printf '  # recovery 写坏时：长按电源 10s 回 Android（boot 分区未动）；再用 tools/recover-orig.sh 从 Android 侧回写 stock recovery\n'
        fi
        if [ "$TIER" = "critical" ]; then
            printf '  # 注意：不要同时覆盖 recovery 槽——它是无 USB 情况下唯一的远程入口\n'
        fi
    )"
    ROLLBACK_HINT="$lines"
}
build_rollback_hint
printf '%s\n' "$ROLLBACK_HINT" | sed 's/^/        /'

if [ "$PRINT_ROLLBACK" = "1" ]; then
    rc_ok "--print-rollback：以上为回滚命令，未写设备"
    if rc_summary; then exit 0; else exit 1; fi
fi

if [ "$DRY_RUN" = "1" ]; then
    # 主机镜像的自动上传计划
    if [ -n "$HOST_IMAGE" ] && [ -z "$DEVICE_IMAGE" ]; then :; fi
    if [ -n "$HOST_IMAGE" ] && [ "$STREAM" != "1" ]; then
        if rc_remote_stat "$DEVICE_IMAGE" 2>/dev/null; then
            if rc_remote_md5 "$DEVICE_IMAGE" 2>/dev/null && [ "$RC_MD5" = "$IMG_MD5" ]; then
                rc_ok "设备已有同 md5 镜像，execute 时会直接 dd（无需上传）"
            else
                rc_info "execute 时：设备镜像 md5 不同 → 先 put-file.sh 重传 $DEVICE_IMAGE"
            fi
        else
            if [ "$NO_UPLOAD" = "1" ]; then
                rc_die "设备上没有 $DEVICE_IMAGE 且指定了 --no-upload" 1
            fi
            rc_info "execute 时：先 put-file.sh 上传 $(basename -- "$HOST_IMAGE") → $DEVICE_IMAGE，再 dd"
        fi
    fi
    rc_ok "dry-run 通过：所有前置检查 OK，未写设备"
    if rc_summary; then exit 0; else exit 1; fi
fi

# ===========================================================================
# 7. 执行
# ===========================================================================
rc_step "7/8 写入"
if [ "$ASSUME_YES" != "1" ]; then
    if [ -t 0 ]; then
        rc_warn "即将把 $(rc_hsize "$IMG_SIZE") 写入 $PARTITION ($TARGET_DEV)"
        printf '请在终端输入 "FLASH %s" 确认：' "$PARTITION"
        read -r ans
        [ "$ans" = "FLASH $PARTITION" ] || rc_die "确认字符串不匹配，已取消（未写任何分区）" 4
    else
        rc_die "--execute 在非交互环境必须加 --yes（安全确认）" 4
    fi
fi

# 7a. 设备驻留：必要时上传
if [ "$STREAM" != "1" ] && [ -n "$HOST_IMAGE" ]; then
    NEED_UPLOAD=1
    if rc_remote_stat "$DEVICE_IMAGE" 2>/dev/null; then
        if rc_remote_md5 "$DEVICE_IMAGE" 2>/dev/null && [ "$RC_MD5" = "$IMG_MD5" ]; then
            NEED_UPLOAD=0
            rc_ok "设备镜像已存在且 md5 一致，跳过上传"
        fi
    fi
    if [ "$NEED_UPLOAD" = "1" ]; then
        if [ "$NO_UPLOAD" = "1" ]; then rc_die "--no-upload 但设备镜像缺失/不一致" 1; fi
        rc_info "上传镜像到 $DEVICE_IMAGE ..."
        put_args=(--file "$HOST_IMAGE" --dest "$R_IMAGES" --name "$(basename -- "$DEVICE_IMAGE")" --force --no-sha256
                  --host "$REMOTE_HOST" --port "$REMOTE_PORT" --user "$REMOTE_USER")
        [ -n "${SSH_KEY:-}" ] && put_args+=(--key "$SSH_KEY")
        bash "$RTOOLS/put-file.sh" "${put_args[@]}" || {
            rc_info "提示：/cache 只有 256 MiB；大镜像请用 --stream 直接流式写分区（不经 /cache）"
            rc_die "put-file.sh 上传失败，未写分区" 1
        }
        # 上传后重新校验设备镜像
        rc_remote_stat "$DEVICE_IMAGE" || rc_die "上传后仍找不到设备镜像" 3
        rc_remote_md5 "$DEVICE_IMAGE" || rc_die "上传后设备 md5 计算失败" 3
        [ "$RC_MD5" = "$IMG_MD5" ] || rc_die "上传后设备镜像 md5 不一致（$RC_MD5 ≠ $IMG_MD5），未写分区" 3
        IMG_SIZE="$RC_ST_SIZE"
        rc_ok "上传后设备镜像校验通过"
    fi
fi

# 7b. 预读当前内容（关键分区 undo 点已在 preflight 校验过则跳过；recovery 记录用）
if [ "$TIER" = "critical" ] && [ "$NEED_PRECHECK" = "1" ]; then
    # 已在第 5 步 execute 分支做过；这里不重复
    :
elif [ "$PARTITION" = "recovery" ]; then
    rc_info "读取当前 recovery 分区 md5（写前记录）..."
    if rc_remote_readback_md5 "$TARGET_DEV" "$P_SIZE"; then
        CUR_MD5="$RC_RB_MD5"
        rc_info "写前 recovery md5: $CUR_MD5"
    else
        CUR_MD5=""
        rc_warn "写前 md5 读取失败"
    fi
fi

WRITE_STARTED=0
write_failed() {
    rc_bad "$1"
    rc_say ""
    rc_say "$ROLLBACK_HINT"
    rc_info "设备侧审计日志: $R_FLASH_HISTORY"
    rc_summary
    exit 3
}

WRITE_STARTED=1
T0=$(date +%s)
if [ "$STREAM" = "1" ]; then
    rc_info "流式写入 $IMG_SIZE B → $TARGET_DEV（ssh 管道，无进度显示）..."
    rc_remote_stream_to_dev "$HOST_IMAGE" "$TARGET_DEV" || {
        rc_warn "流式写入失败（可能中途断开）"
        write_failed "写入失败：$TARGET_DEV 可能处于半写状态"
    }
else
    rc_info "设备内 dd $DEVICE_IMAGE → $TARGET_DEV ..."
    rc_remote_flash_file "$DEVICE_IMAGE" "$TARGET_DEV" || {
        rc_warn "dd 失败输出：$(printf '%s' "$RC_FLASH_OUT" | tail -n 3 | tr '\n' ' ')"
        write_failed "写入失败：$TARGET_DEV 可能处于半写状态"
    }
fi
T1=$(date +%s)
DUR=$((T1 - T0))
[ "$DUR" -le 0 ] && DUR=1
SPEED=$((IMG_SIZE / DUR))
rc_ok "写入完成：$(rc_hsize "$IMG_SIZE")，耗时 ${DUR}s（约 $(rc_hsize "$SPEED")/s）"

# ===========================================================================
# 8. 回读校验 + 审计 + 结论
# ===========================================================================
rc_step "8/8 写后回读校验"
rc_info "回读 $TARGET_DEV 前 $IMG_SIZE B 的 md5（设备本地读，只回传 32B）..."
READBACK_OK=0
if rc_remote_readback_md5 "$TARGET_DEV" "$IMG_SIZE"; then
    RB_MD5="$RC_RB_MD5"
    if [ "$RB_MD5" = "$( [ -n "$EXPECTED_MD5" ] && echo "$EXPECTED_MD5" || echo "$IMG_MD5" )" ]; then
        rc_ok "回读 md5 一致：$RB_MD5"
        READBACK_OK=1
    else
        rc_bad "回读 md5 不一致：设备 $RB_MD5 / 期望 ${EXPECTED_MD5:-$IMG_MD5}"
    fi
else
    rc_bad "回读 md5 失败（设备读回出错）"
    RB_MD5=""
fi

# 设备侧审计（best-effort）
HIST_LINE="$(date '+%F %T %z') part=$PARTITION dev=$TARGET_DEV size=$IMG_SIZE image=${DEVICE_IMAGE:-$HOST_IMAGE} md5=$IMG_MD5 expected=${EXPECTED_MD5:-auto} stream=$STREAM readback=${RB_MD5:-FAIL} result=$([ "$READBACK_OK" = "1" ] && echo OK || echo FAIL) tool=flash-partition.sh host=$(hostname 2>/dev/null)"
printf '%s\n' "$HIST_LINE" | rc_remote_append_file "$R_FLASH_HISTORY" 2>/dev/null && rc_ok "设备审计日志已追加: $R_FLASH_HISTORY" || rc_warn "设备审计日志写入失败（不影响结果）"

if [ "$READBACK_OK" != "1" ]; then
    if [ "$AUTO_ROLLBACK" = "1" ] && [ -n "$DEV_BACKUP" ] && [ -n "$DEV_BACKUP_MD5" ]; then
        # 回滚前再次确认备份尺寸 == 分区尺寸；回读必须按整分区 P_SIZE 读，
        # 不能用备份自身大小 DEV_BACKUP_SIZE（截断备份会“半写却报回滚通过”）。
        if [ "$DEV_BACKUP_SIZE" != "$P_SIZE" ]; then
            rc_bad "自动回滚拒绝：备份尺寸 ${DEV_BACKUP_SIZE} B ≠ 分区 $P_SIZE B（备份截断/异常，拒绝半写回滚）"
        else
            rc_warn "--auto-rollback：用设备备份 $DEV_BACKUP 自动回滚..."
            if rc_remote_flash_file "$DEV_BACKUP" "$TARGET_DEV" && \
               rc_remote_readback_md5 "$TARGET_DEV" "$P_SIZE" && \
               [ "$RC_RB_MD5" = "$DEV_BACKUP_MD5" ]; then
                rc_ok "自动回滚完成并校验通过（整分区 $P_SIZE B 回读 md5=$DEV_BACKUP_MD5）"
                rc_info "设备已回到写入前状态；请检查镜像/分区后重试"
                rc_summary
                exit 5
            fi
            rc_bad "自动回滚失败 → 需要人工回滚（见下）"
        fi
    elif [ "$AUTO_ROLLBACK" = "1" ]; then
        rc_warn "--auto-rollback 跳过：回滚源在主机上（非设备驻留），请手工执行下方命令"
    fi
    write_failed "写后校验失败：分区内容可疑"
fi

rc_say ""
rc_ok "刷写成功：$PARTITION ($TARGET_DEV) ← $(rc_hsize "$IMG_SIZE") md5=$IMG_MD5"
rc_info "写前 md5: ${CUR_MD5:-（未记录）}"
rc_info "写后回读: $RB_MD5"
if [ "$PARTITION" = "recovery" ]; then
    rc_info "下一步：reboot 进新 recovery（测试）或 reboot-android 回系统："
    rc_cmd "ssh -i $SSH_KEY -p $REMOTE_PORT root@$REMOTE_HOST 'netrec-ctl reboot-android'"
    rc_info "新 recovery 重启后若 150s 内没联网，看门狗会自动回 Android（misc BCB 已设计好）"
elif [ "$PARTITION" = "boot" ]; then
    rc_info "下一步：重启进 Android 验证 boot；失败则从 recovery 用回滚命令恢复"
    rc_cmd "ssh -i $SSH_KEY -p $REMOTE_PORT root@$REMOTE_HOST 'netrec-ctl reboot-android'"
elif [ "$PARTITION" = "system" ]; then
    rc_info "下一步：重启进 Android 验证 system；失败则从 recovery 流式回滚 system"
fi
rc_say "$ROLLBACK_HINT"
if rc_summary; then exit 0; else exit 1; fi
