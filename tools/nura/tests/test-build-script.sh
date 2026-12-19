#!/bin/bash
# test-build-script.sh — host-side tests for tools/build-nura-recovery.sh
# R23 fixes (no real build, no network, no device, no repo artifacts touched):
#
#   P1-4  cold-cache find_or_fetch capture is clean (msg/ok/download -> stderr;
#         stdout carries only the resolved path)
#   P1-5  missing touch GUI binary fails preflight with an actionable hint;
#         NETREC_GUI_BIN override is accepted; --src moves default WORK/CACHE
#   P1-6  keyless authorized_keys branch (inside --selftest)
#   P1-7  git metadata + report JSON without git / with malformed GIT_DIRTY
#   P2    --src-derived WORK/CACHE, explicit --work/--cache override,
#         shell syntax gate + py_compile hook present, --help clean
#
#   tools/nura/tests/test-build-script.sh
#
# Exit 0 = all tests passed.
set -u

TESTS_DIR=$(cd "$(dirname "$0")" && pwd)
NURA_DIR=$(cd "$TESTS_DIR/.." && pwd)
REPO_DIR=$(cd "$NURA_DIR/../.." && pwd)
BUILD="$REPO_DIR/tools/build-nura-recovery.sh"
BASEPATH=$PATH

TMPBASE=$(mktemp -d "${TMPDIR:-/tmp}/netrec-build-test.XXXXXX") || {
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
    mkdir -p "$CASE"
    if ( "$_tf" ) >"$TMPBASE/.out" 2>"$TMPBASE/.err"; then
        ok "$_tn"
    else
        bad "$_tn"
        sed 's/^/      /' "$TMPBASE/.out" "$TMPBASE/.err" 2>/dev/null | head -n 60
    fi
}

assert_eq() {
    [ "$2" = "$3" ] && return 0
    printf 'ASSERT-EQ   [%s]: got [%s] want [%s]\n' "$1" "$2" "$3"
    return 1
}
assert_ne() {
    [ "$2" != "$3" ] && return 0
    printf 'ASSERT-NE   [%s]: got unexpected [%s]\n' "$1" "$2"
    return 1
}
assert_has() {
    case "$2" in
        *"$3"*) return 0 ;;
    esac
    printf 'ASSERT-HAS  [%s]: needle [%s] not found; output was:\n-----8<-----\n%s\n----->8-----\n' \
        "$1" "$3" "$2"
    return 1
}
assert_not_has() {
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
assert_file_has() {
    if [ ! -r "$2" ]; then
        printf 'ASSERT-FILE [%s]: file missing: %s\n' "$1" "$2"
        return 1
    fi
    grep -qF -- "$3" "$2" 2>/dev/null && return 0
    printf 'ASSERT-FILE [%s]: [%s] not found in %s\n' "$1" "$3" "$2"
    return 1
}

# ---------------------------------------------------------------------------
# fixture tree: fake public-export repo (no netrec-gui), fake curl, tiny apks
# ---------------------------------------------------------------------------
FIXT="$TMPBASE/fixtures"
prepare_fixtures() {
    mkdir -p "$FIXT/apks" "$FIXT/fakebin" "$FIXT/emptyhome" \
        "$FIXT/kbuild/boot/dtbs/qcom" "$FIXT/kbuild/lib/modules/6.0.0" \
        "$FIXT/fwbuild/lib/firmware/ath10k/WCN3990/hw1.0" \
        "$FIXT/repo/tools"

    # kernel apk: gzip vmlinuz, 74714-byte DTB (magic OK, body invalid -> the
    # fixture build stops deterministically at step 2b DTB patch), 200 modules.
    printf 'fake kernel image\n' | gzip -c >"$FIXT/kbuild/boot/vmlinuz"
    python3 - "$FIXT/kbuild/boot/dtbs/qcom/msm8998-xiaomi-sagit.dtb" <<'PY'
import sys
with open(sys.argv[1], 'wb') as f:
    f.write(b'\xd0\x0d\xfe\xed' + b'\x00' * (74714 - 4))
PY
    _i=0
    while [ "$_i" -lt 200 ]; do
        printf 'x' >"$FIXT/kbuild/lib/modules/6.0.0/m${_i}.ko.xz"
        _i=$((_i + 1))
    done
    tar -C "$FIXT/kbuild" -czf "$FIXT/apks/linux-postmarketos-qcom-msm8998-6.0-r3.apk" \
        boot/vmlinuz boot/dtbs/qcom/msm8998-xiaomi-sagit.dtb lib/modules 2>/dev/null

    printf 'ath10k-board-2\n' >"$FIXT/fwbuild/lib/firmware/ath10k/WCN3990/hw1.0/board-2.bin"
    printf 'ath10k-fw-5\n' >"$FIXT/fwbuild/lib/firmware/ath10k/WCN3990/hw1.0/firmware-5.bin"
    tar -C "$FIXT/fwbuild" -czf "$FIXT/apks/firmware-xiaomi-sagit-1-r2.apk" lib/firmware 2>/dev/null
    printf 'pd-mapper-apk\n' >"$FIXT/apks/pd-mapper-1.1-r0.apk"
    printf 'qcom-diag-apk\n' >"$FIXT/apks/qcom-diag-0_git20250324-r1.apk"

    cat >"$FIXT/fakebin/curl" <<'SH'
#!/bin/sh
# fake curl: -o <path> <url>; copies $FAKE_APK_DIR/<url basename> to <path>.
out=""
url=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        -o) out=${2:-}; shift 2 ;;
        --retry|--retry-delay|--connect-timeout) shift 2 ;;
        http://*|https://*) url=$1; shift ;;
        *) shift ;;
    esac
done
[ -n "$url" ] && printf '%s\n' "$url" >>"${FAKE_CURL_LOG:-/dev/null}"
[ -n "$out" ] || exit 22
_src="${FAKE_APK_DIR:-}/${url##*/}"
[ -s "$_src" ] || { echo "fake curl: 404 $url" >&2; exit 22; }
cp "$_src" "$out" || exit 22
SH
    chmod +x "$FIXT/fakebin/curl"

    # fake repo shaped like the public export: no tools/nura/netrec-gui binary
    cp "$BUILD" "$FIXT/repo/tools/build-nura-recovery.sh"
    cp "$REPO_DIR/tools/bootimg.py" "$FIXT/repo/tools/bootimg.py"
    tar -C "$REPO_DIR/tools" -cf - \
        --exclude='nura/netrec-gui' --exclude='nura/netrec-web-aarch64' \
        --exclude='nura/tests' --exclude='nura/__pycache__' \
        nura | tar -C "$FIXT/repo/tools" -xf -
    [ ! -e "$FIXT/repo/tools/nura/netrec-gui" ] || {
        echo "fixture setup: netrec-gui unexpectedly copied" >&2; return 1; }
    [ ! -e "$FIXT/repo/tools/nura/netrec-web-aarch64" ] || {
        echo "fixture setup: netrec-web-aarch64 unexpectedly copied" >&2; return 1; }
    printf '#!/bin/sh\necho fake-gui\n' >"$FIXT/fake-gui"
    chmod +x "$FIXT/fake-gui"
    # public-export fixture: no netrec-web binary in repo; package C static
    # assets are present in the real repo, but create deterministic fixtures
    # here so this test also works from partial checkouts.
    printf '#!/bin/sh\necho fake-netrec-web\n' >"$FIXT/fake-web"
    chmod +x "$FIXT/fake-web"
    mkdir -p "$FIXT/repo/tools/nura/netrec-web/static/assets"
    printf '<!doctype html><title>fixture</title>\n' \
        >"$FIXT/repo/tools/nura/netrec-web/static/index.html"
    printf '/* fixture */\n' \
        >"$FIXT/repo/tools/nura/netrec-web/static/assets/app.js"
    return 0
}

run_fixture_build() { # $1 tag  $2 gui mode (override|unset)  rest = build args
    _rf_tag=$1
    _rf_gui=$2
    shift 2
    local -a _rf_env=(env -u WORK -u CACHE -u SRC -u OUT -u PUBKEY
        -u SSH_KEY_HOME -u SSH_KEY_CACHE -u NETREC_WEB_BIN -u NETREC_WEB_STATIC_DIR
        PATH="$FIXT/fakebin:$BASEPATH" HOME="$FIXT/emptyhome"
        FAKE_APK_DIR="$FIXT/apks" FAKE_CURL_LOG="$CASE/curl-$_rf_tag.log"
        NETREC_WEB_BIN="$FIXT/fake-web"
        NETREC_WEB_STATIC_DIR="$FIXT/repo/tools/nura/netrec-web/static")
    if [ "$_rf_gui" = "override" ]; then
        _rf_env+=(NETREC_GUI_BIN="$FIXT/fake-gui")
    else
        _rf_env+=(NETREC_GUI_BIN=)
    fi
    "${_rf_env[@]}" bash "$FIXT/repo/tools/build-nura-recovery.sh" "$@" \
        >"$CASE/$_rf_tag.out" 2>"$CASE/$_rf_tag.err"
    echo $? >"$CASE/$_rf_tag.rc"
}

# ===========================================================================
# tests
# ===========================================================================
case_help() {
    bash "$BUILD" --help >"$CASE/help.out" 2>"$CASE/help.err"
    _rc=$?
    assert_eq help_rc "$_rc" 0 || return 1
    _h=$(cat "$CASE/help.out")
    assert_has usage_usage "$_h" "Usage: tools/build-nura-recovery.sh" || return 1
    assert_has usage_src "$_h" "--src DIR" || return 1
    assert_has usage_selftest "$_h" "--selftest" || return 1
    assert_has usage_gui "$_h" "NETREC_GUI_BIN" || return 1
    assert_has usage_web "$_h" "NETREC_WEB_BIN" || return 1
    assert_has usage_work "$_h" "Defaults: --work defaults to <src>/r13/build" || return 1
    assert_not_has usage_code_leak "$_h" "set -euo pipefail" || return 1
}

case_selftest() {
    bash "$BUILD" --selftest >"$CASE/st.out" 2>"$CASE/st.err"
    _rc=$?
    assert_eq selftest_rc "$_rc" 0 || { cat "$CASE/st.out" "$CASE/st.err"; return 1; }
    _o=$(cat "$CASE/st.out")
    assert_has result "$_o" "SELFTEST RESULT:" || return 1
    assert_has no_fail "$_o" "0 failed" || return 1
    assert_has keyless "$_o" "SELFTEST PASS  keyless: empty 0600 authorized_keys" || return 1
    assert_has git_nogit "$_o" "SELFTEST PASS  git absent: rev=unknown, dirty=0" || return 1
    assert_has json_nogit "$_o" "SELFTEST PASS  report JSON: no-git rev=unknown dirty=0" || return 1
    assert_has json_web "$_o" "gui/web/sshd metadata" || return 1
    assert_has json_bad_dirty "$_o" "SELFTEST PASS  report JSON: non-numeric GIT_DIRTY tolerated" || return 1
    assert_has syntax_reject "$_o" "SELFTEST PASS  syntax gate rejects a broken script" || return 1
}

case_missing_gui() {
    mkdir -p "$CASE/nosrc"
    run_fixture_build miss unset --src "$CASE/nosrc" --out "$CASE/out"
    _rc=$(cat "$CASE/miss.rc")
    assert_ne miss_rc "$_rc" 0 || return 1
    _err=$(cat "$CASE/miss.err")
    assert_has gui_missing "$_err" "touch GUI binary missing or not executable" || return 1
    assert_has gui_hint_build "$_err" "cd gui && ./build.sh aarch64" || return 1
    assert_has gui_hint_env "$_err" "NETREC_GUI_BIN=<path>" || return 1
    assert_has gui_public "$_err" "public source export intentionally omits" || return 1
    assert_not_has no_step1 "$_err" "== step 1/10" || return 1
    assert_not_has no_download "$_err" "[build] download" || return 1
    _out=$(cat "$CASE/miss.out")
    assert_not_has stdout_clean "$_out" "[build]" || return 1
    assert_not_has stdout_clean2 "$_out" "[ ok  ]" || return 1
    assert_no_file no_curl_log "$CASE/curl-miss.log" || return 1
}

case_missing_web() {
    mkdir -p "$CASE/nosrc"
    env -u WORK -u CACHE -u SRC -u OUT -u PUBKEY -u SSH_KEY_HOME -u SSH_KEY_CACHE \
        -u NETREC_WEB_BIN -u NETREC_WEB_STATIC_DIR \
        PATH="$FIXT/fakebin:$BASEPATH" HOME="$FIXT/emptyhome" \
        NETREC_GUI_BIN="$FIXT/fake-gui" \
        bash "$FIXT/repo/tools/build-nura-recovery.sh" --src "$CASE/nosrc" --out "$CASE/out" \
        >"$CASE/missw.out" 2>"$CASE/missw.err"
    _rc=$?
    assert_ne missw_rc "$_rc" 0 || return 1
    _err=$(cat "$CASE/missw.err")
    assert_has web_missing "$_err" "web console binary missing or not executable" || return 1
    assert_has web_hint_build "$_err" "NETREC_WEB_BIN=<path>" || return 1
    assert_has web_hint_make "$_err" "make -C tools/nura/netrec-web TARGET=aarch64" || return 1
    assert_not_has web_no_step1 "$_err" "== step 1/10" || return 1
    _out=$(cat "$CASE/missw.out")
    assert_not_has web_stdout_clean "$_out" "[build]" || return 1
    assert_no_file web_no_curl_log "$CASE/curl-missw.log" || return 1
}

case_cold_cache_src() {
    rm -rf "$CASE/src" "$CASE/out"
    run_fixture_build cold override --src "$CASE/src" --out "$CASE/out"
    _rc=$(cat "$CASE/cold.rc")
    assert_ne cold_rc "$_rc" 0 || return 1
    _err=$(cat "$CASE/cold.err")
    assert_has gui_override "$_err" "gui   = $FIXT/fake-gui (NETREC_GUI_BIN)" || return 1
    assert_has web_override "$_err" "web   = $FIXT/fake-web (NETREC_WEB_BIN)" || return 1
    assert_has webui_derived "$_err" "webui = $FIXT/repo/tools/nura/netrec-web/static" || return 1
    assert_has work_derived "$_err" "work  = $CASE/src/r13/build" || return 1
    assert_has cache_derived "$_err" "cache = $CASE/src/r13/cache" || return 1
    assert_has step1 "$_err" "== step 1/10" || return 1
    assert_has step2 "$_err" "== step 2/10" || return 1
    assert_has step2b "$_err" "== step 2b/10" || return 1
    assert_has dtb_stop "$_err" "DTB reserved-memory patch failed" || return 1
    # P1-4: captured apk paths are clean (no [build]/download text inside)
    assert_has path_kernel "$_err" "kernel apk : $CASE/src/r13/cache/apk/linux-postmarketos-qcom-msm8998-6.0-r3.apk (" || return 1
    assert_has path_fw "$_err" "firmware   : $CASE/src/r13/cache/apk/firmware-xiaomi-sagit-1-r2.apk (" || return 1
    assert_has path_pd "$_err" "pd-mapper  : $CASE/src/r13/cache/apk/pd-mapper-1.1-r0.apk" || return 1
    assert_has path_qd "$_err" "qcom-diag  : $CASE/src/r13/cache/apk/qcom-diag-0_git20250324-r1.apk" || return 1
    _out=$(cat "$CASE/cold.out")
    assert_not_has stdout_build "$_out" "[build]" || return 1
    assert_not_has stdout_ok "$_out" "[ ok  ]" || return 1
    assert_not_has stdout_warn "$_out" "[warn ]" || return 1
    assert_not_has stdout_fail "$_out" "[fail ]" || return 1
    # cold cache: all four apks fetched into the --src-derived cache
    for _a in linux-postmarketos-qcom-msm8998-6.0-r3.apk firmware-xiaomi-sagit-1-r2.apk \
              pd-mapper-1.1-r0.apk qcom-diag-0_git20250324-r1.apk; do
        assert_file "apk $_a" "$CASE/src/r13/cache/apk/$_a" || return 1
    done
    assert_eq curl_count "$(wc -l <"$CASE/curl-cold.log" | tr -d ' ')" 4 || return 1
    assert_file_has curl_kernel "$CASE/curl-cold.log" "linux-postmarketos-qcom-msm8998-6.0-r3.apk" || return 1
    assert_file extracted_vmlinuz "$CASE/src/r13/build/extract/kernel/boot/vmlinuz" || return 1
    assert_no_file no_image "$CASE/out/netrec-nura.img" || return 1
}

case_work_cache_override() {
    rm -rf "$CASE/src2" "$CASE/custom-work" "$CASE/custom-cache" "$CASE/out2"
    run_fixture_build ovr override --src "$CASE/src2" --out "$CASE/out2" \
        --work "$CASE/custom-work" --cache "$CASE/custom-cache"
    _rc=$(cat "$CASE/ovr.rc")
    assert_ne ovr_rc "$_rc" 0 || return 1
    _err=$(cat "$CASE/ovr.err")
    assert_has work_override "$_err" "work  = $CASE/custom-work" || return 1
    assert_has cache_override "$_err" "cache = $CASE/custom-cache" || return 1
    assert_has kernel_apk "$_err" "kernel apk : $CASE/custom-cache/apk/linux-postmarketos-qcom-msm8998-6.0-r3.apk (" || return 1
    assert_file apk_custom "$CASE/custom-cache/apk/linux-postmarketos-qcom-msm8998-6.0-r3.apk" || return 1
    assert_has ovr_stop "$_err" "DTB reserved-memory patch failed" || return 1
    assert_eq ovr_curl_count "$(wc -l <"$CASE/curl-ovr.log" | tr -d ' ')" 4 || return 1
}

case_init_web_wiring() {
    _i=$(cat "$REPO_DIR/tools/nura/init")
    assert_has web_start "$_i" "/usr/bin/netrec-web --port 8080" || return 1
    assert_has web_root "$_i" "/usr/share/netrec-web" || return 1
    assert_has web_super "$_i" "web console gone, restarting" || return 1
}

case_static_gates_wiring() {
    _b=$(cat "$BUILD")
    assert_has p14_msg_stderr "$_b" "printf '\\033[1;34m[build]\\033[0m %s\\n' \"\$*\" >&2" || return 1
    assert_has p15_preflight "$_b" "touch GUI binary missing or not executable" || return 1
    assert_has p15b_web_preflight "$_b" "web console binary missing or not executable" || return 1
    assert_has p15b_web_install "$_b" "install -D -m 0755 \"\$WEB_BIN\" \"\$ROOT/usr/bin/netrec-web\"" || return 1
    assert_has p15b_web_static_gate "$_b" "web console static index missing" || return 1
    assert_has p16_install_fn "$_b" "install_authorized_keys" || return 1
    assert_has p17_git_fn "$_b" "git_dirty_count_safe" || return 1
    assert_not_has p17_old_pipefail "$_b" 'GIT_DIRTY=$(git -C "$REPO_DIR" status --porcelain 2>/dev/null | wc -l || echo "?")' || return 1
    assert_has sh_gate "$_b" "check_shell_syntax \"\${_shell_scripts[@]}\"" || return 1
    assert_has py_compile "$_b" "python3 -m py_compile" || return 1
    assert_has selftest_flag "$_b" "--selftest) SELFTEST=1" || return 1
}

# ===========================================================================
# run
# ===========================================================================
echo "== build-nura-recovery.sh host tests (R23 P1-4/P1-5/P1-6/P1-7/P2) =="
echo "   build: $BUILD"
echo "   tmp  : $TMPBASE"

if ! prepare_fixtures; then
    echo "fixture setup failed" >&2
    exit 2
fi

t "P2 --help: clean usage with --src/--selftest/NETREC_GUI_BIN" case_help
t "P1-6/7 + P2 --selftest: keyless keys, no-git git info, report JSON, syntax gate" case_selftest
t "P1-5 missing GUI binary -> actionable preflight failure (no downloads)" case_missing_gui
t "web console: missing netrec-web binary -> actionable preflight failure (no downloads)" case_missing_web
t "P1-4/P1-5/P2 cold-cache fixture build: clean capture, NETREC_GUI_BIN, --src moves WORK/CACHE" case_cold_cache_src
t "P2 explicit --work/--cache still override --src-derived defaults" case_work_cache_override
t "init: netrec-web starts on :8080 and is supervised" case_init_web_wiring
t "static wiring: stderr progress, preflight, git helper, sh -n + py_compile gates" case_static_gates_wiring

echo
if [ "$FAIL" -eq 0 ]; then
    echo "== result: $PASS passed, 0 failed =="
    exit 0
fi
echo "== result: $PASS passed, $FAIL failed =="
echo "   failed: $FAILED"
exit 1
