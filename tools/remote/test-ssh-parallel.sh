#!/usr/bin/env bash
# =============================================================================
# test-ssh-parallel.sh — host-side self-test for tools/remote/ssh-parallel.sh
#
# 用假 ssh / 假 sshpass 完整验证参数解析、目标解析（recovery 别名 / user@host
# / :port / 逗号空格分隔）、dry-run 输出、并发聚合、退出码、--jobs 限流、
# --file 走 stdin、--password 的 sshpass 路径与缺失提示。
#
# 不连手机、不连网络：--ssh-bin 指向本脚本生成的 fake-ssh（记录 argv/时间、
# 按目标名返回 0 或非 0），真实 /usr/bin/ssh 完全不会被调用。
#
#   tools/remote/test-ssh-parallel.sh
#
# 退出码：0 全过；1 有失败。
# =============================================================================
set -uo pipefail

SELFTEST_DIR=$(cd "$(dirname "$0")" && pwd)
SP="$SELFTEST_DIR/ssh-parallel.sh"
TMPBASE=$(mktemp -d "${TMPDIR:-/tmp}/ssh-parallel-test.XXXXXX") || {
    echo "cannot create a temp dir under ${TMPDIR:-/tmp}" >&2
    exit 2
}
trap 'rm -rf "$TMPBASE"' EXIT INT TERM HUP

PASS=0
FAIL=0
FAILED=""

ok()  { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$1"; }
bad() {
    FAIL=$((FAIL + 1)); FAILED="${FAILED}${1}, "
    printf 'FAIL  %s\n' "$1"
}

# ---------------------------------------------------------------------------
# fake ssh / fake sshpass
# ---------------------------------------------------------------------------
make_fakes() {
    mkdir -p "$CASE/bin" "$CASE/tmp" "$CASE/sshlog"
    cat >"$CASE/bin/fake-ssh" <<'EOS'
#!/bin/bash
# fake ssh: [options] -p PORT user@host [cmd...]
log="${FAKE_SSH_LOG:-/dev/null}"
port=""
key=""
target=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        -o) shift 2 ;;
        -i) key=$2; shift 2 ;;
        -p) port=$2; shift 2 ;;
        -*) shift ;;
        *)  target=$1; shift; break ;;
    esac
done
cmd="$*"
printf 'START %s %s\n' "$target" "$(date +%s%N)" >>"$log"
stdin_data=""
if [ "$cmd" = "sh -s" ]; then
    stdin_data=$(cat)
    printf 'STDIN %s %s\n' "$target" "$(printf '%s' "$stdin_data" | tr '\n' '|')" >>"$log"
fi
printf 'OUT %s port=%s key=%s cmd=%s\n' "$target" "$port" "$key" "$cmd"
[ -n "$stdin_data" ] && printf 'STDINOUT %s\n' "$(printf '%s' "$stdin_data" | tr '\n' '|')"
host=${target##*@}
host=${host%:*}
rc=0
case "$host" in
    *bad*) rc=${FAKE_SSH_BAD_RC:-3} ;;
esac
if [ -n "${FAKE_SSH_STDERR:-}" ]; then
    printf '%s\n' "$FAKE_SSH_STDERR" >&2
fi
sleep "${FAKE_SSH_DELAY:-0.2}"
printf 'END %s %s\n' "$target" "$(date +%s%N)" >>"$log"
exit "$rc"
EOS
    cat >"$CASE/bin/sshpass" <<'EOS'
#!/bin/bash
# fake sshpass: record -e + SSHPASS, then exec the remaining command
log="${FAKE_SSHPASS_LOG:-/dev/null}"
printf 'SSHPASS_ARGS %s PASS=%s\n' "$*" "${SSHPASS:-}" >>"$log"
case "${1:-}" in
    -e) shift ;;
    -p) shift 2 ;;
esac
exec "$@"
EOS
    chmod +x "$CASE/bin/fake-ssh" "$CASE/bin/sshpass"
}

# fresh case dir + default env
new_case() {
    CASE="$TMPBASE/$(printf '%s' "$1" | tr -c 'A-Za-z0-9' '_')"
    rm -rf "$CASE"; mkdir -p "$CASE"
    export CASE
    make_fakes
    export FAKE_SSH="$CASE/bin/fake-ssh"
    export FAKE_SSH_LOG="$CASE/sshlog/invocations.log"
    export FAKE_SSHPASS_LOG="$CASE/sshlog/sshpass.log"
    export FAKE_SSH_DELAY=0.05
    export FAKE_SSH_BAD_RC=3
    export TMPDIR="$CASE/tmp"
    : >"$FAKE_SSH_LOG"; : >"$FAKE_SSHPASS_LOG"
    BASEPATH_SAVED=${BASEPATH_SAVED:-$PATH}
    export PATH="$CASE/bin:$BASEPATH_SAVED"
}

# run ssh-parallel, capture combined output + rc
run_sp() {
    OUT=$(bash "$SP" "$@" 2>&1)
    RC=$?
    return 0
}

assert_rc()  { [ "$RC" = "$1" ] && return 0; printf 'ASSERT-RC got %s want %s\n' "$RC" "$1"; return 1; }
assert_has() {
    case "$OUT" in *"$2"*) return 0 ;; esac
    printf 'ASSERT-HAS [%s]: missing [%s]; output:\n%s\n' "$1" "$2" "$OUT"
    return 1
}
assert_not() {
    case "$OUT" in *"$2"*) ;; *) return 0 ;; esac
    printf 'ASSERT-NOT [%s]: unexpected [%s]; output:\n%s\n' "$1" "$2" "$OUT"
    return 1
}
assert_file_has() {
    grep -qF -- "$3" "$2" 2>/dev/null && return 0
    printf 'ASSERT-FILE [%s]: [%s] not in %s\n' "$1" "$3" "$2"
    return 1
}
count_lines() { printf '%s\n' "$OUT" | grep -cF -- "$1" 2>/dev/null; }
now_ms() { local n; n=$(date +%s%N); printf '%s' "$((n / 1000000))"; }

BASEPATH_SAVED=$PATH
export HOME_SAVED=${HOME:-}

# ---------------------------------------------------------------------------
# 1. dry-run: 默认目标 recovery = 192.168.2.240:22，不调用 ssh
# ---------------------------------------------------------------------------
case_dryrun_default() {
    new_case dryrun_default
    run_sp --dry-run --cmd id --ssh-bin "$FAKE_SSH" || true
    assert_rc 0 || return 1
    assert_has "dry-run marker" "[dry-run]" || return 1
    assert_has "default target" "root@192.168.2.240" || return 1
    assert_has "default port" "-p 22" || return 1
    assert_has "command shown" " id" || return 1
    [ -s "$FAKE_SSH_LOG" ] && { printf 'fake ssh was called in dry-run\n'; return 1; }
    return 0
}

# ---------------------------------------------------------------------------
# 2. dry-run: 多目标（逗号+空格）、user@host、自定义端口
# ---------------------------------------------------------------------------
case_dryrun_targets() {
    new_case dryrun_targets
    run_sp --dry-run --targets "recovery recovery:2222 root@10.0.0.9:22 10.0.0.7:2200" \
        --cmd id --ssh-bin "$FAKE_SSH" || true
    assert_rc 0 || return 1
    assert_eq_count=4
    [ "$(count_lines '[dry-run]')" -eq "$assert_eq_count" ] || {
        printf 'expected %s dry-run lines, got %s\n' "$assert_eq_count" "$(count_lines '[dry-run]')"; return 1; }
    assert_has "alias with port" "root@192.168.2.240" || return 1
    assert_has "port 2222" "-p 2222" || return 1
    assert_has "explicit user" "root@10.0.0.9" || return 1
    assert_has "other target" "root@10.0.0.7" || return 1
    assert_has "other port" "-p 2200" || return 1
    return 0
}

# ---------------------------------------------------------------------------
# 3. dry-run: --key / --timeout / --user / host-key 选项
# ---------------------------------------------------------------------------
case_dryrun_options() {
    new_case dryrun_options
    : >"$CASE/key.test"
    run_sp --dry-run --targets "10.0.0.5:22" --key "$CASE/key.test" --user tester \
        --timeout 3 --cmd id --ssh-bin "$FAKE_SSH" || true
    assert_rc 0 || return 1
    assert_has "key passed" "-i $CASE/key.test" || return 1
    assert_has "user override" "tester@10.0.0.5" || return 1
    assert_has "connect timeout" "ConnectTimeout=3" || return 1
    assert_has "no strict host key by default" "StrictHostKeyChecking=no" || return 1
    assert_has "known hosts discarded" "UserKnownHostsFile=/dev/null" || return 1
    # strict mode
    run_sp --dry-run --targets "10.0.0.5:22" --strict-host-key --cmd id --ssh-bin "$FAKE_SSH" || true
    assert_has "strict host key" "StrictHostKeyChecking=accept-new" || return 1
    assert_not "strict does not use /dev/null" "UserKnownHostsFile=/dev/null" || return 1
    return 0
}

# ---------------------------------------------------------------------------
# 4. dry-run: --file（打印 sh -s < file）与 --password 掩码
# ---------------------------------------------------------------------------
case_dryrun_file_and_password() {
    new_case dryrun_file
    printf 'echo file-mode\n' >"$CASE/script.sh"
    run_sp --dry-run --file "$CASE/script.sh" --ssh-bin "$FAKE_SSH" || true
    assert_rc 0 || return 1
    assert_has "file mode sh -s" "sh -s" || return 1
    assert_has "file path" "$CASE/script.sh" || return 1
    [ -s "$FAKE_SSH_LOG" ] && { printf 'fake ssh was called in dry-run\n'; return 1; }
    # password dry-run: sshpass present (fake) -> masked, real password absent
    run_sp --dry-run --password 'S3CR3T-CODE' --cmd id --ssh-bin "$FAKE_SSH" || true
    assert_rc 0 || return 1
    assert_has "sshpass prefix" "sshpass -p" || return 1
    assert_not "password not leaked" "S3CR3T-CODE" || return 1
    [ -s "$FAKE_SSHPASS_LOG" ] && { printf 'fake sshpass was called in dry-run\n'; return 1; }
    return 0
}

# ---------------------------------------------------------------------------
# 5. --password 没有 sshpass 时的提示（真实执行必须失败并说明原因）
# ---------------------------------------------------------------------------
case_password_without_sshpass() {
    new_case password_without_sshpass
    # PATH 里没有 sshpass（只保留系统命令），真实执行必须报错并给提示
    mkdir -p "$CASE/bin2"
    cp "$CASE/bin/fake-ssh" "$CASE/bin2/fake-ssh"
    OUT=$(PATH="$CASE/bin2:/usr/bin:/bin" bash "$SP" --password 'X' --cmd id --ssh-bin "$CASE/bin2/fake-ssh" 2>&1)
    RC=$?
    assert_rc 2 || return 1
    assert_has "sshpass missing hint" "sshpass" || return 1
    assert_has "install hint" "pacman -S sshpass" || return 1
    assert_has "key alternative" "--key" || return 1
    return 0
}

# ---------------------------------------------------------------------------
# 6. 真实并发执行：逐目标输出 + 退出码聚合
# ---------------------------------------------------------------------------
case_parallel_aggregation() {
    new_case parallel_aggregation
    run_sp --targets "good1:22 good2:22 bad1:22" --cmd id --ssh-bin "$FAKE_SSH" || true
    assert_rc 1 || return 1
    assert_has "good1 output" "OUT root@good1" || return 1
    assert_has "bad1 marked rc=3" "rc=3" || return 1
    assert_has "summary ok count" "2 ok, 1 failed" || return 1
    assert_has "per-target rc line OK" "OK    rc=0" || return 1
    assert_has "per-target rc line FAIL" "FAIL  rc=3" || return 1
    assert_eq_log=3
    grep -q '^START' "$FAKE_SSH_LOG" || return 1
    [ "$(grep -c '^START' "$FAKE_SSH_LOG")" -eq "$assert_eq_log" ] || return 1
    return 0
}

case_all_ok() {
    new_case all_ok
    run_sp --targets "a1:22 a2:2222" --cmd 'uname -a' --ssh-bin "$FAKE_SSH" || true
    assert_rc 0 || return 1
    assert_has "summary all ok" "2 ok, 0 failed" || return 1
    return 0
}

# ---------------------------------------------------------------------------
# 7. --file：脚本内容通过 stdin 交给远端 `sh -s`
# ---------------------------------------------------------------------------
case_file_stdin() {
    new_case file_stdin
    printf 'echo scripted\nuname -r\n' >"$CASE/script.sh"
    run_sp --file "$CASE/script.sh" --targets "h1:22" --ssh-bin "$FAKE_SSH" || true
    assert_rc 0 || return 1
    assert_file_has "stdin delivered" "$FAKE_SSH_LOG" "STDIN root@h1"
    assert_file_has "script body delivered" "$FAKE_SSH_LOG" "echo scripted|uname -r"
    assert_has "stdin echoed in output" "STDINOUT" || return 1
    return 0
}

# ---------------------------------------------------------------------------
# 8. --password：走 sshpass，密码经 SSHPASS 环境变量（不进 argv）
# ---------------------------------------------------------------------------
case_password_sshpass() {
    new_case password_sshpass
    run_sp --targets "h1:22" --password 'MY-CODE' --cmd id --ssh-bin "$FAKE_SSH" || true
    assert_rc 0 || return 1
    assert_file_has "sshpass used with -e" "$FAKE_SSHPASS_LOG" "SSHPASS_ARGS -e"
    assert_file_has "password passed via env" "$FAKE_SSHPASS_LOG" "PASS=MY-CODE"
    assert_not "password not in argv/output" "MY-CODE" || return 1
    return 0
}

# ---------------------------------------------------------------------------
# 9. --jobs 限流：并行跑 < 串行跑
# ---------------------------------------------------------------------------
case_jobs_parallelism() {
    new_case jobs_parallelism
    export FAKE_SSH_DELAY=0.5
    _t0=$(now_ms)
    run_sp --targets "j1:22 j2:22 j3:22" --cmd id --ssh-bin "$FAKE_SSH" || true
    _parallel_ms=$(( $(now_ms) - _t0 ))
    assert_rc 0 || return 1
    _t0=$(now_ms)
    run_sp --jobs 1 --targets "j1:22 j2:22 j3:22" --cmd id --ssh-bin "$FAKE_SSH" || true
    _serial_ms=$(( $(now_ms) - _t0 ))
    assert_rc 0 || return 1
    [ "$_parallel_ms" -lt 1300 ] || { printf 'parallel run too slow: %sms\n' "$_parallel_ms"; return 1; }
    [ "$_serial_ms" -ge 1400 ] || { printf '--jobs 1 run not serialized: %sms\n' "$_serial_ms"; return 1; }
    [ "$_parallel_ms" -lt "$_serial_ms" ] || { printf 'parallel %sms !< serial %sms\n' "$_parallel_ms" "$_serial_ms"; return 1; }
    return 0
}

# ---------------------------------------------------------------------------
# 10. --quiet：成功目标不打印正文，但汇总仍打印
# ---------------------------------------------------------------------------
case_quiet() {
    new_case quiet
    run_sp --quiet --targets "q1:22 badq:22" --cmd id --ssh-bin "$FAKE_SSH" || true
    assert_rc 1 || return 1
    assert_not "quiet hides success body" "OUT root@q1" || return 1
    assert_has "quiet still shows failure body" "OUT root@badq" || return 1
    assert_has "quiet summary" "1 ok, 1 failed" || return 1
    return 0
}

# ---------------------------------------------------------------------------
# 11. 参数错误
# ---------------------------------------------------------------------------
case_usage_errors() {
    new_case usage_errors
    run_sp --dry-run --ssh-bin "$FAKE_SSH" || true
    assert_rc 2 || return 1
    run_sp --dry-run --cmd id --file "$CASE/x" --ssh-bin "$FAKE_SSH" || true
    assert_rc 2 || return 1
    run_sp --dry-run --cmd id --bogus-opt || true
    assert_rc 2 || return 1
    run_sp --dry-run --cmd id --jobs nope --ssh-bin "$FAKE_SSH" || true
    assert_rc 2 || return 1
    run_sp --dry-run --cmd id --timeout nope --ssh-bin "$FAKE_SSH" || true
    assert_rc 2 || return 1
    run_sp --dry-run --cmd id --targets '   ' --ssh-bin "$FAKE_SSH" || true
    assert_rc 2 || return 1
    run_sp --dry-run --cmd id --file "$CASE/does-not-exist" --ssh-bin "$FAKE_SSH" || true
    assert_rc 2 || return 1
    return 0
}

# ---------------------------------------------------------------------------
# 12. ssh 可执行文件不存在 -> 明确报错
# ---------------------------------------------------------------------------
case_missing_ssh_bin() {
    new_case missing_ssh_bin
    run_sp --cmd id --ssh-bin "$CASE/bin/definitely-not-ssh" || true
    assert_rc 2 || return 1
    assert_has "missing ssh hint" "找不到 ssh" || return 1
    return 0
}

# ---------------------------------------------------------------------------
# run
# ---------------------------------------------------------------------------
echo "== ssh-parallel host tests =="
t() {
    _tn=$1; _tf=$2
    if ( "$_tf" ) >"$TMPBASE/.out" 2>"$TMPBASE/.err"; then
        ok "$_tn"
    else
        bad "$_tn"
        sed 's/^/      /' "$TMPBASE/.out" "$TMPBASE/.err" 2>/dev/null | head -n 40
    fi
}
# bring OUT/RC assertions into subshell scope (case functions use them globally)
t "dry-run default target recovery + no ssh call" case_dryrun_default
t "dry-run multi targets alias/user/port" case_dryrun_targets
t "dry-run key/timeout/user/host-key options" case_dryrun_options
t "dry-run --file and --password masking" case_dryrun_file_and_password
t "password without sshpass -> hint rc=2" case_password_without_sshpass
t "parallel execution aggregation (rc/exit code)" case_parallel_aggregation
t "all targets ok -> rc 0" case_all_ok
t "--file delivered over stdin as 'sh -s'" case_file_stdin
t "--password through sshpass -e (no argv leak)" case_password_sshpass
t "--jobs 1 serializes, default runs parallel" case_jobs_parallelism
t "--quiet hides successful bodies only" case_quiet
t "usage errors -> rc 2" case_usage_errors
t "missing ssh binary -> rc 2" case_missing_ssh_bin

printf '\n== %d passed, %d failed ==\n' "$PASS" "$FAIL"
if [ "$FAIL" -ne 0 ]; then
    printf 'FAILED: %s\n' "${FAILED%, }"
    exit 1
fi
exit 0
