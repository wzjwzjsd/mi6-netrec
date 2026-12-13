#!/usr/bin/env bash
# =============================================================================
# dev-loop.sh — Nura recovery 开发闭环：构建 → 刷 recovery → 重启进 recovery →
#               等 ssh → 收日志/截图（主机侧，R15c）
#
# 用途：迭代 recovery 镜像时不想每次手敲 4 步命令。默认 dry-run，只打印计划；
# `--execute --yes` 才会真的构建/刷机/重启（刷写复用 tools/nura-test.sh，
# 它内部再调用 tools/flash-recovery.sh 的 Android 侧安全流水线，只写 recovery 槽）。
#
# 用法：
#   ./tools/remote/dev-loop.sh                      # dry-run：打印完整计划
#   ./tools/remote/dev-loop.sh --execute --yes      # 构建 + 刷 + 等 ssh + 收日志
#   ./tools/remote/dev-loop.sh --execute --yes --skip-build       # 只刷已有镜像
#   ./tools/remote/dev-loop.sh --execute --yes --skip-flash --fb  # 只等 ssh + 截图/收日志
#
# 说明：构建/刷写两段需要**手机在 Android 系统且无线 adb 在线**
#       （192.168.2.100:5555，临时 root /data/local/tmp/exploit1）；
#       等 ssh/收日志段需要 recovery 已联网（dropbear 22/2222）。
# 退出码：0 成功；1 构建失败；2 用法；3 刷写/启动失败；4 等 ssh 超时
# =============================================================================
set -uo pipefail

RC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=remote-common.sh
. "$RC_DIR/remote-common.sh"

usage() { sed -n '2,24p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2; }

IMAGE="${IMAGE:-$ROOT_DIR/artifacts/nura/netrec-nura.img}"
BUILD_SCRIPT="$ROOT_DIR/tools/build-nura-recovery.sh"
NURA_TEST="$ROOT_DIR/tools/nura-test.sh"
SKIP_BUILD=0
SKIP_FLASH=0
SKIP_COLLECT=0
DO_FB=0
EXECUTE=0
ASSUME_YES=0
WAIT_SEC=300
BUILD_ARGS=""

while [ $# -gt 0 ]; do
    case "$1" in
        --image)        IMAGE="${2:?}"; shift 2 ;;
        --skip-build)   SKIP_BUILD=1; shift ;;
        --skip-flash)   SKIP_FLASH=1; shift ;;
        --skip-collect) SKIP_COLLECT=1; shift ;;
        --fb)           DO_FB=1; shift ;;
        --wait)         WAIT_SEC="${2:?}"; shift 2 ;;
        --build-args)   BUILD_ARGS="${2:?}"; shift 2 ;;
        --execute)      EXECUTE=1; shift ;;
        --yes)          ASSUME_YES=1; shift ;;
        --host)         REMOTE_HOST="${2:?}"; shift 2 ;;
        --port)         REMOTE_PORT="${2:?}"; shift 2 ;;
        --key)          SSH_KEY="${2:?}"; shift 2 ;;
        -h|--help)      usage ;;
        *) rc_say "未知参数: $1"; usage ;;
    esac
done

TS="$(date +%Y%m%d-%H%M%S)"
LOOP_LOG="$ARTIFACTS_DIR/dev-loop-$TS.log"
mkdir -p "$ARTIFACTS_DIR"

DRY_RUN=1; [ "$EXECUTE" = "1" ] && DRY_RUN=0
rc_init_log dev-loop "$([ "$DRY_RUN" = "1" ] && echo dryrun || echo execute)"
[ "$DRY_RUN" = "1" ] && rc_warn "DRY-RUN：只打印计划，不构建/不刷机/不重启（--execute --yes 才执行）"

MAX_IMG=67108864   # recovery 分区 64 MiB
BUILD_RC=0; FLASH_RC=0; SSH_OK=0

# ---------------------------------------------------------------------------
rc_step "1/5 前置检查"
[ -f "$BUILD_SCRIPT" ] && rc_ok "构建脚本存在 $BUILD_SCRIPT" || rc_warn "构建脚本不存在: $BUILD_SCRIPT"
[ -f "$NURA_TEST" ] && rc_ok "nura-test.sh 存在 $NURA_TEST" || rc_warn "nura-test.sh 不存在: $NURA_TEST"
if [ "$SKIP_BUILD" = "1" ]; then
    [ -f "$IMAGE" ] && rc_ok "镜像存在（--skip-build）: $IMAGE" || rc_bad "镜像不存在: $IMAGE"
else
    rc_info "将构建: bash $BUILD_SCRIPT $BUILD_ARGS"
fi
if [ "$SKIP_FLASH" != "1" ]; then
    if command -v adb >/dev/null 2>&1; then
        rc_ok "adb 可用（刷 recovery 需要 Android 侧无线 adb）"
    else
        rc_bad "主机没有 adb；--skip-flash 或装 adb 后再刷"
    fi
fi
[ -f "$SSH_KEY" ] && rc_ok "ssh 私钥存在 $SSH_KEY" || rc_warn "ssh 私钥不存在: $SSH_KEY"
rc_info "目标 recovery ssh: $REMOTE_USER@$REMOTE_HOST:22/2222；等待上限 ${WAIT_SEC}s"

if [ "$DRY_RUN" = "1" ]; then
    rc_step "计划"
    [ "$SKIP_BUILD" = "1" ] || rc_cmd "bash $BUILD_SCRIPT $BUILD_ARGS"
    [ "$SKIP_FLASH" = "1" ] || rc_cmd "bash $NURA_TEST --image $IMAGE --execute --yes"
    rc_cmd "（轮询 $REMOTE_HOST:22/2222，最多 ${WAIT_SEC}s）"
    [ "$SKIP_COLLECT" = "1" ] || rc_cmd "bash $RTOOLS/collect-logs.sh$([ "$DO_FB" = "1" ] && echo ' --fb')"
    rc_ok "dry-run 通过"
    rc_summary
    exit 0
fi
[ "$ASSUME_YES" = "1" ] || rc_die "--execute 需要 --yes（会真的刷 recovery 槽并重启手机）" 2

# ---------------------------------------------------------------------------
if [ "$SKIP_BUILD" != "1" ]; then
    rc_step "2/5 构建镜像"
    if [ ! -f "$BUILD_SCRIPT" ]; then rc_die "构建脚本缺失" 1; fi
    # shellcheck disable=SC2086
    bash "$BUILD_SCRIPT" $BUILD_ARGS 2>&1 | tee -a "$LOOP_LOG"
    BUILD_RC=${PIPESTATUS[0]}
    if [ "$BUILD_RC" != "0" ]; then
        rc_bad "构建失败 rc=$BUILD_RC"
        rc_summary
        exit 1
    fi
    rc_ok "构建成功"
else
    rc_step "2/5 构建镜像（--skip-build）"
fi

if [ ! -f "$IMAGE" ]; then
    rc_bad "构建后仍找不到镜像: $IMAGE"
    rc_summary
    exit 1
fi
IMG_SZ="$(rc_host_size "$IMAGE")"
IMG_MD5="$(rc_host_md5 "$IMAGE")"
IMG_MAGIC="$(head -c 8 "$IMAGE" 2>/dev/null | od -An -c | tr -d ' \n')"
rc_ok "镜像 $IMAGE"
rc_info "大小 $(rc_hsize "$IMG_SZ") md5=$IMG_MD5"
if [ "$IMG_SZ" -gt "$MAX_IMG" ]; then
    rc_bad "镜像超过 recovery 分区大小（$IMG_SZ > $MAX_IMG）"
    rc_summary
    exit 1
fi
if [ "$IMG_MAGIC" != "ANDROID!" ]; then
    rc_bad "镜像头不是 ANDROID!（$IMG_MAGIC），拒绝刷入"
    rc_summary
    exit 1
fi
rc_ok "镜像头 ANDROID! 校验通过、大小 ≤ 64 MiB"

# ---------------------------------------------------------------------------
if [ "$SKIP_FLASH" != "1" ]; then
    rc_step "3/5 刷 recovery + 重启进 recovery（复用 nura-test.sh）"
    [ -f "$NURA_TEST" ] || rc_die "nura-test.sh 不存在" 1
    bash "$NURA_TEST" --image "$IMAGE" --execute --yes 2>&1 | tee -a "$LOOP_LOG"
    FLASH_RC=${PIPESTATUS[0]}
    if [ "$FLASH_RC" = "0" ]; then
        rc_ok "nura-test.sh：recovery 网络已起来（rc=0）"
    else
        rc_warn "nura-test.sh rc=$FLASH_RC（刷写失败或 recovery 未在 300s 内联网；继续尝试等 ssh）"
    fi
else
    rc_step "3/5 刷 recovery（--skip-flash）"
fi

# ---------------------------------------------------------------------------
rc_step "4/5 等待 recovery ssh（最多 ${WAIT_SEC}s）"
rc_ssh_setup
DEADLINE=$(( $(date +%s) + WAIT_SEC ))
while [ "$(date +%s)" -lt "$DEADLINE" ]; do
    for p in "$REMOTE_PORT" "$REMOTE_PORT_ALT"; do
        if "$REMOTE_SSH_BIN" "${RC_SSH_OPTS[@]}" -p "$p" "$RC_SSH_TARGET" true 2>/dev/null; then
            REMOTE_PORT="$p"
            SSH_OK=1
            break
        fi
    done
    [ "$SSH_OK" = "1" ] && break
    sleep 5
done
if [ "$SSH_OK" = "1" ]; then
    rc_ok "ssh 已通：$RC_SSH_TARGET:$REMOTE_PORT"
else
    rc_bad "${WAIT_SEC}s 内 recovery ssh 未起来"
    rc_info "看门狗应在 150-240s 把设备带回 Android；收集 /cache 日志："
    rc_cmd "bash $RTOOLS/collect-logs.sh --via adb"
fi

# ---------------------------------------------------------------------------
if [ "$SKIP_COLLECT" != "1" ]; then
    rc_step "5/5 收日志/状态（+截图）"
    log_ts_before="$(ls -d "$ARTIFACTS_DIR"/remote-logs-* 2>/dev/null | tail -n 1 || true)"
    collect_args=()
    [ "$DO_FB" = "1" ] && collect_args+=(--fb)
    if bash "$RTOOLS/collect-logs.sh" "${collect_args[@]}" 2>&1 | tee -a "$LOOP_LOG"; then
        rc_ok "日志收集完成"
    else
        rc_warn "日志收集失败（见上）"
    fi
    newest="$(ls -d "$ARTIFACTS_DIR"/remote-logs-* 2>/dev/null | tail -n 1 || true)"
    [ -n "$newest" ] && rc_info "日志目录: $newest"
else
    rc_step "5/5 收日志（--skip-collect）"
fi

# ---------------------------------------------------------------------------
rc_step "结果"
rc_info "镜像: $IMAGE（$(rc_hsize "$IMG_SZ")，md5=$IMG_MD5）"
[ "$SKIP_FLASH" = "1" ] || rc_info "nura-test 日志: $(ls -d "$ARTIFACTS_DIR"/nura-test-* 2>/dev/null | tail -n 1 || echo '（无）')"
rc_info "本次循环日志: $LOOP_LOG"
if [ "$SSH_OK" = "1" ]; then
    rc_ok "dev-loop 成功：recovery ssh 可用"
    rc_info "下一步： ./tools/remote/rssh.sh 'netrec-ctl status'"
    rc_info "         ./tools/remote/fb-screenshot.sh"
    rc_info "         ./tools/remote/put-file.sh --file <本地文件>   # 传到 /cache/images"
    rc_summary
    exit 0
fi
rc_bad "dev-loop 结束但 ssh 不可用（rc: build=$BUILD_RC flash=$FLASH_RC）"
rc_summary
exit 4
