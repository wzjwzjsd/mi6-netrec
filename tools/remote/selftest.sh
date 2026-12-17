#!/usr/bin/env bash
# =============================================================================
# selftest.sh — tools/remote 离线自测（不连手机、不刷机、不写任何真实设备）
#
# 用 test/fake-ssh + test/fake-scp + test/fake-adb + 假设备目录（artifacts/ 下）
# 完整跑通参数解析 / dry-run / 分区发现（含 LUN 字母漂移）/ 传输校验（scp、HTTP、
# ssh 流）/ 刷写前检查 / 回读校验 / 回滚提示 / 自动回滚 / 日志收集 / 截图 / dev-loop
# dry-run 等全部主机可测逻辑；失败注入覆盖写失败、md5 不一致、设备不可达。
#
# 用法：
#   ./tools/remote/selftest.sh            # 跑全部用例
#   ./tools/remote/selftest.sh -v         # 额外打印每个用例输出尾部
#
# 退出码：0 全过；1 有失败。日志：artifacts/remote-selftest/。
# =============================================================================
set -uo pipefail

TESTDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"   # tools/remote
RTOOLS="$TESTDIR"
TESTBIN="$TESTDIR/test"
ROOT_DIR="$(cd "$RTOOLS/../.." && pwd)"
VERBOSE=0
[ "${1:-}" = "-v" ] && VERBOSE=1

BASE="$ROOT_DIR/artifacts/remote-selftest"
FAKE="$BASE/dev"
FIX="$BASE/fixtures"
LOG="$BASE/selftest.log"
rm -rf "$BASE"
mkdir -p "$FAKE" "$FIX"
: >"$LOG"

PASS=0; FAIL=0
T_NAME=""; T_ERRS=""; OUT=""; RC=0

say()  { printf '%s\n' "$*" | tee -a "$LOG"; }
head1() { say ""; say "$*"; }

t_begin() { T_NAME="$1"; T_ERRS=""; }
t_run()   { OUT="$("$@" 2>&1)"; RC=$?; }
t_rc()    { [ "$RC" = "$1" ] || T_ERRS="$T_ERRS rc=$RC(want $1)"; }
t_has()   { printf '%s' "$OUT" | grep -qF -- "$1" || T_ERRS="$T_ERRS 缺'$1'"; }
t_not()   { printf '%s' "$OUT" | grep -qF -- "$1" && T_ERRS="$T_ERRS 不该有'$1'"; }
t_file()  { [ -e "$1" ] || T_ERRS="$T_ERRS 缺文件$1"; }
t_nofile(){ [ -e "$1" ] && T_ERRS="$T_ERRS 不该有文件$1"; }
t_cmp()   { cmp -s "$1" "$2" || T_ERRS="$T_ERRS 内容不同:$(basename "$1")"; }
t_eq()    { [ "$1" = "$2" ] || T_ERRS="$T_ERRS '$1'!='$2'"; }
t_end() {
    { echo "### $T_NAME rc=$RC errs=${T_ERRS:-none}"; printf '%s\n' "$OUT"; echo; } >>"$LOG"
    if [ -z "$T_ERRS" ]; then
        PASS=$((PASS + 1)); printf '  %sPASS%s  %s\n' $'\033[32m' $'\033[0m' "$T_NAME"
    else
        FAIL=$((FAIL + 1)); printf '  %sFAIL%s  %s：%s\n' $'\033[31m' $'\033[0m' "$T_NAME" "$T_ERRS"
        if [ "$VERBOSE" = "1" ]; then printf '%s\n' "$OUT" | tail -n 25 | sed 's/^/        | /'; fi
    fi
    T_NAME=""; T_ERRS=""
}

# ---------------------------------------------------------------------------
# 环境：全部指向假设备
# ---------------------------------------------------------------------------
export REMOTE_SSH_BIN="$TESTBIN/fake-ssh"
export REMOTE_SCP_BIN="$TESTBIN/fake-scp"
export REMOTE_HOST="192.168.2.240"
export REMOTE_PORT="22"
export SSH_KEY="/dev/null"
export NO_COLOR=1
export FAKE_DEV_ROOT="$FAKE"
export FAKE_STATE="$FAKE/.state"
export MI6_BACKUP_DIR="$FAKE/backup"
export ARTIFACTS_DIR="$FAKE/artifacts"
export LOG_DIR="$FAKE/artifacts"
export FAKE_FREE_KB=200000
# 安全护栏：默认把 adb 指向 /bin/false，任何意外的 adb 调用都不会碰到真机；
# 需要测试 adb 兜底的用例用 `env ADB_BIN=...` 显式覆盖成 fake-adb。
export ADB_BIN=/bin/false

# ---------------------------------------------------------------------------
# 假设备文件系统 + 夹具镜像
# ---------------------------------------------------------------------------
mkdir -p "$FAKE"/{cache/images,tmp,images,root,dev,etc,run,data/local/tmp,backup/partitions,artifacts,.state}
mkdir -p "$FIX"

mk_bootimg() { # $1=path $2=size
    python3 - "$1" "$2" <<'PY'
import sys
path, size = sys.argv[1], int(sys.argv[2])
data = bytearray(b'ANDROID!' + b'\x00' * 4088)
data += bytes((i * 37 + 11) % 256 for i in range(max(0, size - len(data))))
open(path, 'wb').write(bytes(data[:size]))
PY
}
mk_ext4() { # $1=path $2=size
    python3 - "$1" "$2" <<'PY'
import sys
path, size = sys.argv[1], int(sys.argv[2])
data = bytearray(size)
data[0:1024] = b'\x00' * 1024
data[1080:1082] = b'\x53\xef'
data[1024:1080] = bytes((i * 7 + 3) % 256 for i in range(56))
open(path, 'wb').write(bytes(data))
PY
}
mk_zeros() { # $1=path $2=size [$3=header]
    python3 - "$1" "$2" "${3:-}" <<'PY'
import sys
path, size = sys.argv[1], int(sys.argv[2])
hdr = sys.argv[3].encode() if len(sys.argv) > 3 else b''
data = bytearray(size)
data[:len(hdr)] = hdr
open(path, 'wb').write(bytes(data))
PY
}

# 64 MiB 的备份/分区夹具（recovery、boot）
mk_zeros "$FIX/recovery-backup.img" 67108864 "ANDROID!"
mk_zeros "$FIX/boot-backup.img" 67108864 "ANDROID!"
cp "$FIX/recovery-backup.img" "$FAKE/backup/partitions/recovery.img"
cp "$FIX/boot-backup.img" "$FAKE/backup/partitions/boot.img"
mkdir -p "$FAKE/cache/images"
cp "$FIX/recovery-backup.img" "$FAKE/cache/recovery-orig.img"
mk_zeros "$FAKE/cache/recovery-orig-truncated.img" 1048576 "ANDROID!"

# 待刷镜像
mk_bootimg "$FIX/netrec-test.img" 262144
mk_bootimg "$FIX/boot-new.img" 262144
mk_zeros "$FIX/notbootimg.zip" 131072 "PK"
mk_ext4 "$FIX/system.raw" 524288
mk_zeros "$FIX/huge.img" 71303168 "ANDROID!"    # 68 MiB > 64 MiB recovery
mk_zeros "$FIX/recovery-truncated.img" 1048576 "ANDROID!"   # 截断备份（1 MiB ≠ 64 MiB）
printf 'this is a test payload for put-file\n' > "$FIX/payload.bin"
head -c 1048576 /dev/urandom >> "$FIX/payload.bin"

# 假 manifest（md5 与文件一致）
{
    md5sum "$FAKE/backup/partitions/recovery.img" | awk '{print $1"  recovery.img"}'
    md5sum "$FAKE/backup/partitions/boot.img" | awk '{print $1"  boot.img"}'
} >"$FAKE/backup/manifest_partitions.md5"

# 假设备日志/状态
printf '[12:00:01] nura netrec boot\n[12:00:02] stage 7: dropbear sshd\n[12:00:03] ===== READY =====\n' \
    >"$FAKE/cache/nura-netrec.log"
printf '[    0.000000] fake dmesg\n' >"$FAKE/cache/nura-dmesg.log"
printf 'gui: fake log line\n' >"$FAKE/cache/nura-gui.log"
: >"$FAKE/data/local/tmp/exploit1"
printf 'fake hostname\n' >"$FAKE/etc/hostname"

# 设备驻留镜像 + 边车（flash-partition 的默认工作对象）
cp "$FIX/netrec-test.img" "$FAKE/cache/images/netrec-test.img"
REAL_MD5="$(md5sum "$FIX/netrec-test.img" | cut -d' ' -f1)"
printf '%s  netrec-test.img\n' "$REAL_MD5" >"$FAKE/cache/images/netrec-test.img.md5"
cp "$FIX/boot-new.img" "$FAKE/cache/images/nosidecar.img"   # 无 .md5 边车，测试 D8
BOOT_NEW_MD5="$(md5sum "$FIX/boot-new.img" | cut -d' ' -f1)"
SYSTEM_MD5="$(md5sum "$FIX/system.raw" | cut -d' ' -f1)"
HUGE_MD5="$(md5sum "$FIX/huge.img" | cut -d' ' -f1)"
REC_BACKUP_MD5="$(md5sum "$FIX/recovery-backup.img" | cut -d' ' -f1)"
BOOT_BACKUP_MD5="$(md5sum "$FIX/boot-backup.img" | cut -d' ' -f1)"

# 主机备份“尺寸对但内容坏/清单不符”夹具（P1-11：清单 md5 复核）
mkdir -p "$FIX/badbackup/partitions"
cp "$FIX/recovery-backup.img" "$FIX/badbackup/partitions/recovery.img"
python3 - "$FIX/badbackup/partitions/recovery.img" <<'PY'
import sys
p = sys.argv[1]
with open(p, 'r+b') as f:
    f.seek(100)
    b = f.read(1)
    f.seek(100)
    f.write(bytes([b[0] ^ 0xFF]))
PY
printf '%s  recovery.img\n' "$REC_BACKUP_MD5" > "$FIX/badbackup/manifest_partitions.md5"

head1 "=== tools/remote selftest（离线假设备，不连手机）==="
say "假设备: $FAKE"
say "夹具  : $FIX"

# ---------------------------------------------------------------------------
head1 "[A] 静态检查"
t_begin "A1 bash -n tools/remote 脚本与 fake 工具"
t_run bash -c 'rc=0; for f in "$@"; do bash -n "$f" || rc=1; done; exit $rc' _ \
    "$RTOOLS"/*.sh "$TESTBIN"/fake-ssh "$TESTBIN"/fake-scp "$TESTBIN"/fake-adb "$TESTBIN"/test-*.sh
t_rc 0; t_end

t_begin "A1b nura 运行脚本 bash -n（netrec-ssh/netrec-wifi 等；P2）"
t_run bash -c 'rc=0; for f in "$@"; do bash -n "$f" || rc=1; done; exit $rc' _ \
    "$ROOT_DIR"/tools/nura/netrec-common.sh "$ROOT_DIR"/tools/nura/netrec-devs.sh \
    "$ROOT_DIR"/tools/nura/netrec-fw.sh "$ROOT_DIR"/tools/nura/netrec-gui.sh \
    "$ROOT_DIR"/tools/nura/netrec-net.sh "$ROOT_DIR"/tools/nura/netrec-ssh.sh \
    "$ROOT_DIR"/tools/nura/netrec-wifi.sh "$ROOT_DIR"/tools/nura/netrec-watchdog.sh \
    "$ROOT_DIR"/tools/nura/netrec-ctl "$ROOT_DIR"/tools/nura/init \
    "$ROOT_DIR"/tools/nura/selftest-host.sh "$ROOT_DIR"/tools/nura/etc/profile
t_rc 0; t_end

t_begin "A1c gui-netrec-ctl.sh 路径存在（R22 并行修改，仅查存在；P2）"
t_run test -f "$ROOT_DIR/tools/nura/gui-netrec-ctl.sh"
t_rc 0; t_end

t_begin "A2 python 语法（http-serve.py）"
t_run python3 -m py_compile "$RTOOLS/http-serve.py"
t_rc 0; t_end

t_begin "A3 默认不写设备（EXECUTE=0 审计）"
t_run bash -c "grep -q '^EXECUTE=0' '$RTOOLS/flash-partition.sh' && grep -q 'DRY_RUN=1' '$RTOOLS/flash-partition.sh'"
t_rc 0; t_end

t_begin "A3b 终止/退出语义静态审计（P0-3）"
t_run bash -c '
  f="$1"
  ! grep -q "rc_bad \"内部错误：recovery 设备与关键分区相同" "$f" &&
  grep -q "rc_die \"内部错误：recovery 设备与关键分区相同" "$f" &&
  grep -q "if rc_summary; then exit 0; else exit 1; fi" "$f"
' _ "$RTOOLS/flash-partition.sh"
t_rc 0; t_end

for tool in put-file flash-partition collect-logs fb-screenshot dev-loop; do
    t_begin "A4 $tool --help 用法"
    t_run bash "$RTOOLS/$tool.sh" --help
    t_rc 2; t_end
done

t_begin "A5 rc_summary：有 FAIL 返回非零、无 FAIL 返回零（P0-3 基础）"
t_run bash -c '
  . "$1/remote-common.sh"
  NO_COLOR=1
  rc_bad "x" >/dev/null
  if rc_summary >/dev/null; then exit 1; fi
  RC_PASS=0; RC_WARN=0; RC_FAIL=0
  rc_ok "x" >/dev/null
  rc_summary >/dev/null
' _ "$RTOOLS"
t_rc 0; t_end

t_begin "A6 flash-recovery dd 输出解析 fixture（BSD/toybox/records；P1-10）"
t_run bash "$TESTBIN/test-flash-recovery-parse.sh"
t_rc 0; t_has "PASS  BSD"; t_has "PASS  toybox"; t_has "RESULT: OK"; t_end

# ---------------------------------------------------------------------------
head1 "[B] ssh 通道与分区发现（LUN 字母漂移）"
t_begin "B1 rssh.sh 连接（fake true）"
t_run bash "$RTOOLS/rssh.sh" -q true
t_rc 0; t_end

t_begin "B2 分区发现-默认字母（recovery=/dev/sda15）"
t_run bash "$RTOOLS/flash-partition.sh" --partition recovery --image "$FIX/netrec-test.img" \
    --expected-md5 "$REAL_MD5"
t_rc 0; t_has "/dev/sda15"; t_has "dry-run 通过"; t_has "LUN 锚点 cache=sda16"; t_end

t_begin "B3 分区发现-LUN 字母漂移（cache LUN→sdb, modem LUN→sdd）"
t_run env FAKE_LUN_L0=sdb FAKE_LUN_L1=sdd FAKE_LUN_L2=sda FAKE_LUN_L3=sde \
    FAKE_LUN_L4=sdc FAKE_LUN_L5=sdf bash "$RTOOLS/flash-partition.sh" --partition recovery \
    --image "$FIX/netrec-test.img" --expected-md5 "$REAL_MD5"
t_rc 0; t_has "/dev/sdb15"; t_not "/dev/sda15"; t_end

t_begin "B4b 分区发现表打印（--print-rollback 输出目标表）"
t_run bash "$RTOOLS/flash-partition.sh" --partition boot --allow-critical --print-rollback
t_rc 0; t_has "boot"; t_has "回滚命令"; t_has "--allow-stale-backup"; t_has "stream"; t_end

t_begin "B5 ssh 不可达（FAKE_SSH_FAIL=1）→ 明确失败"
t_run env FAKE_SSH_FAIL=1 bash "$RTOOLS/flash-partition.sh" --partition recovery \
    --image "$FIX/netrec-test.img" --expected-md5 "$REAL_MD5"
t_rc 1; t_has "ssh 不可达"; t_has "排查"; t_end

t_begin "B6 流式写 dd 失败 → 函数非零（P1-9：不再被 ; sync 掩盖）"
rm -f "$FAKE/dev/sdb1.img"
t_run env FAKE_FAIL_STREAM=1 bash -c '
  . "$1/remote-common.sh"
  rc_ssh_setup
  if rc_remote_stream_to_dev "$2" /dev/sdb1; then echo "STREAM_RC=0"; exit 0; else echo "STREAM_RC=$RC_STREAM_RC"; exit 1; fi
' _ "$RTOOLS" "$FIX/netrec-test.img"
t_rc 1; t_has "STREAM_RC=1"; t_end

t_begin "B7 流式写成功 → 函数零且设备内容一致（P1-9）"
rm -f "$FAKE/dev/sdb2.img"
t_run bash -c '
  . "$1/remote-common.sh"
  rc_ssh_setup
  if rc_remote_stream_to_dev "$2" /dev/sdb2; then echo "STREAM_RC=0"; exit 0; else echo "STREAM_RC=$RC_STREAM_RC"; exit 1; fi
' _ "$RTOOLS" "$FIX/netrec-test.img"
t_rc 0; t_has "STREAM_RC=0"; t_cmp "$FIX/netrec-test.img" "$FAKE/dev/sdb2.img"; t_end

# ---------------------------------------------------------------------------
head1 "[C] put-file：三条通道 + 校验 + 幂等"
t_begin "C1 put-file dry-run 不传文件"
rm -f "$FAKE/cache/images/payload.bin"
t_run bash "$RTOOLS/put-file.sh" --file "$FIX/payload.bin" --dry-run
t_rc 0; t_has "dry-run 通过"; t_has "传输通道: http"; t_nofile "$FAKE/cache/images/payload.bin"; t_end

t_begin "C2 put-file HTTP 传输 + md5 校验 + 边车"
rm -f "$FAKE/cache/images/payload.bin" "$FAKE/cache/images/payload.bin.md5"
t_run bash "$RTOOLS/put-file.sh" --file "$FIX/payload.bin"
t_rc 0; t_has "md5 校验通过"; t_has "已落地"; t_cmp "$FIX/payload.bin" "$FAKE/cache/images/payload.bin"
t_file "$FAKE/cache/images/payload.bin.md5"
t_run bash -c "grep -q '\.bin$' '$FAKE/cache/images/payload.bin.md5' 2>/dev/null && head -1 '$FAKE/cache/images/payload.bin.md5' | grep -q '^[0-9a-f]\{32\} '"
t_rc 0; t_end

t_begin "C3 put-file 幂等（同 md5 直接跳过）"
t_run bash "$RTOOLS/put-file.sh" --file "$FIX/payload.bin"
t_rc 0; t_has "跳过传输"; t_end

t_begin "C4 put-file 已存在且不同 → 拒绝（无 --force）"
printf 'different content\n' >"$FIX/payload.bin"
t_run bash "$RTOOLS/put-file.sh" --file "$FIX/payload.bin"
t_rc 1; t_has "--force"; t_end

t_begin "C5 put-file --force 覆盖"
t_run bash "$RTOOLS/put-file.sh" --file "$FIX/payload.bin" --force
t_rc 0; t_cmp "$FIX/payload.bin" "$FAKE/cache/images/payload.bin"; t_end

t_begin "C6 put-file stream 通道"
rm -f "$FAKE/cache/images/payload.bin"
t_run bash "$RTOOLS/put-file.sh" --file "$FIX/payload.bin" --transport stream
t_rc 0; t_has "md5 校验通过"; t_cmp "$FIX/payload.bin" "$FAKE/cache/images/payload.bin"; t_end

t_begin "C7 put-file scp 通道（设备有 scp 时）"
rm -f "$FAKE/cache/images/payload.bin"
t_run env FAKE_FEATURES="md5sum sha256sum wget cat dd sync blockdev df stat head od mkdir mv rm chmod killall mountpoint netstat awk scp" \
    bash "$RTOOLS/put-file.sh" --file "$FIX/payload.bin" --transport scp
t_rc 0; t_has "传输通道: scp"; t_cmp "$FIX/payload.bin" "$FAKE/cache/images/payload.bin"; t_end

t_begin "C8 put-file HTTP 失败自动降级 stream"
rm -f "$FAKE/cache/images/payload.bin"
t_run env FAKE_FAIL_WGET=1 bash "$RTOOLS/put-file.sh" --file "$FIX/payload.bin"
t_rc 0; t_has "自动降级 stream"; t_cmp "$FIX/payload.bin" "$FAKE/cache/images/payload.bin"; t_end

t_begin "C9 put-file 拒绝白名单外目标目录"
t_run bash "$RTOOLS/put-file.sh" --file "$FIX/payload.bin" --dest /etc
t_rc 2; t_has "白名单"; t_end

t_begin "C10 put-file 空间不足拒绝"
t_run env FAKE_FREE_KB=100 bash "$RTOOLS/put-file.sh" --file "$FIX/payload.bin" --force
t_rc 1; t_has "空间不足"; t_end

# ---------------------------------------------------------------------------
head1 "[D] flash-partition：安全门 + dry-run 前置检查"
t_begin "D1 禁写分区 misc 被硬拒绝"
t_run bash "$RTOOLS/flash-partition.sh" --partition misc --image /cache/images/netrec-test.img
t_rc 1; t_has "禁写分区"; t_has "拒绝写入"; t_end

t_begin "D2 boot 无 --allow-critical 被拒绝"
t_run bash "$RTOOLS/flash-partition.sh" --partition boot --image "$FIX/boot-new.img" \
    --expected-md5 "$BOOT_NEW_MD5"
t_rc 1; t_has "关键分区"; t_has "--allow-critical"; t_end

t_begin "D3 未知分区名被拒绝"
t_run bash "$RTOOLS/flash-partition.sh" --partition bootloader --image "$FIX/boot-new.img"
t_rc 1; t_has "未知"; t_end

t_begin "D4 recovery dry-run 通过且不写设备"
rm -f "$FAKE/dev/sda15.img"
t_run bash "$RTOOLS/flash-partition.sh" --partition recovery --image "$FIX/netrec-test.img" \
    --expected-md5 "$REAL_MD5"
t_rc 0; t_has "dry-run 通过"; t_has "回滚命令"; t_has "设备侧回滚源"; t_nofile "$FAKE/dev/sda15.img"; t_end

t_begin "D5 expected-md5 不符 → 写前拒绝"
t_run bash "$RTOOLS/flash-partition.sh" --partition recovery --image "$FIX/netrec-test.img" \
    --expected-md5 00000000000000000000000000000000
t_rc 1; t_has "md5 与 expected 不一致"; t_end

t_begin "D6 镜像大于分区 → 拒绝"
t_run bash "$RTOOLS/flash-partition.sh" --partition recovery --image "$FIX/huge.img" \
    --stream --expected-md5 "$HUGE_MD5"
t_rc 1; t_has "放不下"; t_end

t_begin "D7 镜像类型错误（zip 当 bootimg）→ 拒绝"
t_run bash "$RTOOLS/flash-partition.sh" --partition recovery --image "$FIX/notbootimg.zip"
t_rc 1; t_has "镜像类型"; t_end

t_begin "D8 execute 缺 expected-md5 → 拒绝"
t_run bash "$RTOOLS/flash-partition.sh" --partition recovery --image /cache/images/nosidecar.img \
    --execute --yes
t_rc 1; t_has "execute 必须提供"; t_end

t_begin "D9 execute 非交互缺 --yes → 取消"
t_run bash "$RTOOLS/flash-partition.sh" --partition recovery --image /cache/images/netrec-test.img \
    --expected-md5 "$REAL_MD5" --execute
t_rc 4; t_has "--yes"; t_end

t_begin "D10 无可写入镜像路径（设备 /dev/zero 被白名单拦）"
t_run bash "$RTOOLS/flash-partition.sh" --partition recovery --image /dev/zero
t_rc 1; t_has "白名单"; t_end

t_begin "D11 显式 --dry-run 合法且不写设备（P1-17）"
rm -f "$FAKE/dev/sda15.img"
t_run bash "$RTOOLS/flash-partition.sh" --partition recovery --image "$FIX/netrec-test.img" \
    --expected-md5 "$REAL_MD5" --dry-run
t_rc 0; t_has "DRY-RUN 模式"; t_has "dry-run 通过"; t_nofile "$FAKE/dev/sda15.img"; t_end

t_begin "D12 --dry-run 与 --execute 互斥 → rc2 且不写（P1-17）"
t_run bash "$RTOOLS/flash-partition.sh" --partition recovery --image "$FIX/netrec-test.img" \
    --expected-md5 "$REAL_MD5" --dry-run --execute
t_rc 2; t_has "互斥"; t_end

t_begin "D13 设备回滚源截断（尺寸≠分区）→ 拒绝（P1-11）"
t_run bash "$RTOOLS/flash-partition.sh" --partition recovery \
    --image "$FIX/netrec-test.img" --expected-md5 "$REAL_MD5" \
    --backup-dev /cache/recovery-orig-truncated.img
t_rc 1; t_has "设备回滚源尺寸不符"; t_not "dry-run 通过"; t_end

t_begin "D14 主机回滚源截断（尺寸≠分区）→ 拒绝（P1-11）"
t_run bash "$RTOOLS/flash-partition.sh" --partition recovery \
    --image "$FIX/netrec-test.img" --expected-md5 "$REAL_MD5" \
    --backup-host "$FIX/recovery-truncated.img"
t_rc 1; t_has "主机回滚源尺寸不符"; t_not "dry-run 通过"; t_end

t_begin "D14b 主机备份尺寸对但 md5 与清单不符 → 拒绝（P1-11）"
t_run env MI6_BACKUP_DIR="$FIX/badbackup" HOST_BACKUP_DIR="$FIX/badbackup/partitions" \
    BACKUP_MANIFEST="$FIX/badbackup/manifest_partitions.md5" \
    bash "$RTOOLS/flash-partition.sh" --partition recovery \
    --image "$FIX/netrec-test.img" --expected-md5 "$REAL_MD5"
t_rc 1; t_has "md5 与清单不一致"; t_not "dry-run 通过"; t_end

# ---------------------------------------------------------------------------
head1 "[E] flash-partition：执行 + 回读 + 回滚"
t_begin "E1 设备驻留 dd 写入 recovery 成功 + 回读 md5"
rm -f "$FAKE/dev/sda15.img"
t_run bash "$RTOOLS/flash-partition.sh" --partition recovery \
    --image /cache/images/netrec-test.img --expected-md5 "$REAL_MD5" --execute --yes
t_rc 0; t_has "回读 md5 一致"; t_has "刷写成功"; t_cmp "$FIX/netrec-test.img" "$FAKE/dev/sda15.img"
t_has "设备审计日志"; t_end

t_begin "E1b 设备审计日志已落盘"
t_run bash -c "grep -q 'part=recovery' '$FAKE/cache/images/flash-history.log'"
t_rc 0; t_end

t_begin "E2 写后回读不一致 → rc3 + 打印回滚命令"
rm -f "$FAKE/dev/sda15.img" "$FAKE/.state/corrupt_used"
t_run env FAKE_CORRUPT_ONCE=1 FAKE_CORRUPT_SIZE=262144 bash "$RTOOLS/flash-partition.sh" --partition recovery \
    --image /cache/images/netrec-test.img --expected-md5 "$REAL_MD5" --execute --yes
t_rc 3; t_has "回读 md5 不一致"; t_has "回滚命令"; t_end

t_begin "E3 --auto-rollback 用设备备份自动回滚 → rc5"
rm -f "$FAKE/dev/sda15.img" "$FAKE/.state/corrupt_used"
t_run env FAKE_CORRUPT_ONCE=1 FAKE_CORRUPT_SIZE=262144 bash "$RTOOLS/flash-partition.sh" --partition recovery \
    --image /cache/images/netrec-test.img --expected-md5 "$REAL_MD5" \
    --execute --yes --auto-rollback
t_rc 5; t_has "自动回滚完成并校验通过"; t_has "整分区 67108864 B 回读"
t_cmp "$FIX/recovery-backup.img" "$FAKE/dev/sda15.img"; t_end

t_begin "E4 dd 失败 → rc3 + 回滚提示"
rm -f "$FAKE/dev/sda15.img"
t_run env FAKE_FAIL_WRITE=1 bash "$RTOOLS/flash-partition.sh" --partition recovery \
    --image /cache/images/netrec-test.img --expected-md5 "$REAL_MD5" --execute --yes
t_rc 3; t_has "写入失败"; t_has "回滚命令"; t_end

t_begin "E4b 流式 dd 失败 → rc3（P1-9：失败不再拖到回读）"
rm -f "$FAKE/dev/sda15.img"
t_run env FAKE_FAIL_STREAM=1 bash "$RTOOLS/flash-partition.sh" --partition recovery \
    --stream --image "$FIX/netrec-test.img" --expected-md5 "$REAL_MD5" --execute --yes
t_rc 3; t_has "流式写入失败"; t_has "写入失败"; t_has "回滚命令"; t_end

# 关键分区 boot：精确 undo 点（假分区内容 == 假主机备份）
rm -f "$FAKE/dev/sde40.img"; cp "$FIX/boot-backup.img" "$FAKE/dev/sde40.img"
t_begin "E5 boot 关键分区 + 精确 undo 点 → 写入成功"
t_run bash "$RTOOLS/flash-partition.sh" --partition boot --image "$FIX/boot-new.img" \
    --expected-md5 "$BOOT_NEW_MD5" --allow-critical --execute --yes
t_rc 0; t_has "undo 点成立"; t_has "回读 md5 一致"; t_end

t_begin "E6 boot 备份≠当前分区 → 拒绝（无 --allow-stale-backup）"
mk_zeros "$FAKE/dev/sde40.img" 67108864
t_run bash "$RTOOLS/flash-partition.sh" --partition boot --image "$FIX/boot-new.img" \
    --expected-md5 "$BOOT_NEW_MD5" --allow-critical --execute --yes
t_rc 1; t_has "备份与当前分区内容不一致"; t_end

t_begin "E6b boot 回滚（当前=坏内容，--allow-stale-backup）成功"
cp "$FIX/boot-backup.img" "$FAKE/dev/sde40.img"          # 模拟“好备份”
t_run bash "$RTOOLS/flash-partition.sh" --stream --image "$FIX/boot-backup.img" \
    --partition boot --expected-md5 "$BOOT_BACKUP_MD5" --allow-critical \
    --allow-stale-backup --execute --yes
t_rc 0; t_has "回读 md5 一致"; t_cmp "$FIX/boot-backup.img" "$FAKE/dev/sde40.img"; t_end

t_begin "E7 system --stream 大分区：默认拒绝缺 undo 点保证"
t_run bash "$RTOOLS/flash-partition.sh" --partition system --stream --image "$FIX/system.raw" \
    --allow-critical --execute --yes --backup-md5 d41d8cd98f00b204e9800998ecf8427e
t_rc 1; t_has "缺少 undo 点保证"; t_end

t_begin "E8 system --stream + --allow-stale-backup 写入成功 + 回读"
rm -f "$FAKE/dev/sde43.img"
t_run bash "$RTOOLS/flash-partition.sh" --partition system --stream --image "$FIX/system.raw" \
    --expected-md5 "$SYSTEM_MD5" --allow-critical --allow-stale-backup --execute --yes \
    --backup-md5 d41d8cd98f00b204e9800998ecf8427e
t_rc 0; t_has "回读 md5 一致"; t_cmp "$FIX/system.raw" "$FAKE/dev/sde43.img"; t_end

t_begin "E9 无任何回滚源 → 拒绝"
mkdir -p "$FAKE/emptybackup"
t_run env MI6_BACKUP_DIR="$FAKE/emptybackup" bash "$RTOOLS/flash-partition.sh" --partition recovery \
    --image /cache/images/netrec-test.img --expected-md5 "$REAL_MD5" --backup-dev /nonexistent/backup.img
t_rc 1; t_has "没有任何回滚源"; t_end

t_begin "E10 显式设备覆盖（NETREC_DEV_RECOVERY）生效并校验尺寸"
rm -f "$FAKE/dev/sda15.img"
t_run env NETREC_DEV_RECOVERY=/dev/sda15 bash "$RTOOLS/flash-partition.sh" \
    --partition recovery --image /cache/images/netrec-test.img --expected-md5 "$REAL_MD5"
t_rc 0; t_has "显式覆盖 recovery=/dev/sda15"; t_end

t_begin "E11 NETREC_DEV_BOOT=<recovery 设备> → 冲突拒绝（P0-3）"
t_run env NETREC_DEV_BOOT=/dev/sda15 bash "$RTOOLS/flash-partition.sh" \
    --partition boot --allow-critical --image "$FIX/boot-new.img" --expected-md5 "$BOOT_NEW_MD5"
t_rc 1; t_has "设备覆盖冲突"; t_has "recovery"; t_not "dry-run 通过"; t_end

t_begin "E12 NETREC_DEV_RECOVERY=<boot 设备> → 冲突拒绝（P0-3）"
t_run env NETREC_DEV_RECOVERY=/dev/sde40 bash "$RTOOLS/flash-partition.sh" \
    --partition recovery --image "$FIX/netrec-test.img" --expected-md5 "$REAL_MD5"
t_rc 1; t_has "设备覆盖冲突"; t_has "boot"; t_not "dry-run 通过"; t_end

t_begin "E13 覆盖到与 recovery 区间重叠的 64MiB 设备 → 拒绝（P0-3）"
t_run env FAKE_EXTRA_PARTS="sda90:131072:270000" NETREC_DEV_BOOT=/dev/sda90 \
    bash "$RTOOLS/flash-partition.sh" --partition boot --allow-critical \
    --image "$FIX/boot-new.img" --expected-md5 "$BOOT_NEW_MD5"
t_rc 1; t_has "区间冲突"; t_has "重叠"; t_not "dry-run 通过"; t_end

t_begin "E14 NETREC_DEV_BOOT=<persist 设备>（同尺寸已知分区）→ 拒绝"
t_run env NETREC_DEV_BOOT=/dev/sda14 bash "$RTOOLS/flash-partition.sh" \
    --partition boot --allow-critical --image "$FIX/boot-new.img" --expected-md5 "$BOOT_NEW_MD5"
t_rc 1; t_has "设备覆盖冲突"; t_has "persist"; t_end

t_begin "E15 逃生口保留：LUN 漂移时覆盖正确设备仍可 dry-run 通过"
t_run env FAKE_LUN_L0=sdb FAKE_LUN_L1=sdd FAKE_LUN_L2=sda FAKE_LUN_L3=sde \
    FAKE_LUN_L4=sdc FAKE_LUN_L5=sdf NETREC_DEV_RECOVERY=/dev/sdb15 \
    bash "$RTOOLS/flash-partition.sh" --partition recovery \
    --image "$FIX/netrec-test.img" --expected-md5 "$REAL_MD5"
t_rc 0; t_has "显式覆盖 recovery=/dev/sdb15"; t_has "dry-run 通过"; t_end

# ---------------------------------------------------------------------------
head1 "[F] collect-logs / fb-screenshot"
t_begin "F1 collect-logs ssh 通道"
OUTDIR="$BASE/collected-ssh"
t_run bash "$RTOOLS/collect-logs.sh" --out "$OUTDIR"
t_rc 0; t_file "$OUTDIR/status.txt"; t_file "$OUTDIR/net.txt"; t_file "$OUTDIR/dmesg.txt"
t_file "$OUTDIR/cache-nura-netrec.log"; t_file "$OUTDIR/SUMMARY.txt"; t_file "$OUTDIR/MANIFEST.txt"
t_run bash -c "grep -q 'CHECK=online' '$OUTDIR/SUMMARY.txt'"
t_rc 0; t_end

t_begin "F2 collect-logs --via adb 兜底（fake adb）"
OUTDIR2="$BASE/collected-adb"
t_run env ADB_BIN="$TESTBIN/fake-adb" ADB_WAIT_SECS=1 \
    bash "$RTOOLS/collect-logs.sh" --via adb --out "$OUTDIR2"
t_rc 0; t_file "$OUTDIR2/cache-nura-netrec.log"
t_run bash -c "grep -q 'nura netrec boot' '$OUTDIR2/cache-nura-netrec.log'"
t_rc 0; t_end

t_begin "F3 collect-logs 两通道都失败 → rc1"
t_run env ADB_BIN=/bin/false ADB_WAIT_SECS=1 \
    bash "$RTOOLS/collect-logs.sh" --via adb --out "$BASE/collected-none"
t_rc 1; t_has "两条通道都没收集到日志"; t_end

t_begin "F4 fb-screenshot 生成 PNG（fake framebuffer 1080x1920）"
SHOT="$BASE/shot.png"
t_run bash "$RTOOLS/fb-screenshot.sh" --out "$SHOT"
t_rc 0; t_file "$SHOT"; t_has "截图完成"
t_run python3 - "$SHOT" <<'PY'
import struct, sys
d = open(sys.argv[1], 'rb').read()
assert d[:8] == b'\x89PNG\r\n\x1a\n', 'not png'
w, h = struct.unpack('>II', d[16:24])
assert (w, h) == (1080, 1920), (w, h)
print('png ok %dx%d %d bytes' % (w, h, len(d)))
PY
t_rc 0; t_has "png ok 1080x1920"; t_end

t_begin "F5 fb-screenshot 无 fb 设备 → 明确失败"
t_run env FAKE_NO_FB=1 bash "$RTOOLS/fb-screenshot.sh" --out "$BASE/shot-no.png"
t_rc 1; t_has "没有可用的 framebuffer"; t_end

# ---------------------------------------------------------------------------
head1 "[G] dev-loop dry-run / http-serve"
t_begin "G1 dev-loop dry-run（skip build/flash/collect）"
t_run bash "$RTOOLS/dev-loop.sh" --skip-build --skip-flash --skip-collect
t_rc 0; t_has "dry-run 通过"; t_end

t_begin "G2 dev-loop --execute 缺 --yes → 拒绝（不构建/不刷机）"
t_run bash "$RTOOLS/dev-loop.sh" --skip-build --skip-flash --skip-collect --execute
t_rc 2; t_has "--yes"; t_end

t_begin "G3 dev-loop dry-run 打印完整计划"
t_run bash "$RTOOLS/dev-loop.sh"
t_rc 0; t_has "nura-test.sh"; t_has "collect-logs.sh"; t_end

t_begin "G4 http-serve.py 独立工作（自动端口 + 下载）"
t_run bash -c '
set -e
dir="$1"; out="$2"
mkdir -p "$dir"; printf "hello-http\n" > "$dir/x.txt"
python3 "'"$RTOOLS"'/http-serve.py" --dir "$dir" --bind 127.0.0.1 --port 0 >"$dir/out.log" 2>"$dir/err.log" &
pid=$!
for i in $(seq 1 50); do grep -q NETREC_HTTP "$dir/out.log" 2>/dev/null && break; sleep 0.1; done
port=$(sed -n "s/^NETREC_HTTP addr=[^ ]* port=\([0-9]*\).*/\1/p" "$dir/out.log")
[ -n "$port" ]
curl -sS "http://127.0.0.1:$port/x.txt" > "$out"
kill $pid 2>/dev/null || true
grep -q hello-http "$out"
' _ "$BASE/httproot" "$BASE/http-out.txt"
t_rc 0; t_end

# ---------------------------------------------------------------------------
head1 "=== 结果 ==="
TOTAL=$((PASS + FAIL))
say "总用例 $TOTAL：PASS=$PASS FAIL=$FAIL"
say "详细日志: $LOG"
if [ "$FAIL" -eq 0 ]; then
    say "SELFTEST: OK ($PASS/$TOTAL PASS, 完全离线，未连接真实设备)"
    exit 0
fi
say "SELFTEST: FAIL ($PASS/$TOTAL PASS)"
exit 1
