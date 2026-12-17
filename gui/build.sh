#!/usr/bin/env bash
# build.sh — one-stop build/run helper for the Mi 6 net-recovery GUI.
#
#   ./build.sh host       build the SDL2 host mock      -> bin/netrec-gui-host
#   ./build.sh aarch64    cross-build the static binary -> bin/netrec-gui-aarch64
#   ./build.sh shots      host build + 14-screen screenshots (-> artifacts/gui-screenshots-v3/)
#   ./build.sh run        build + run the interactive host mock
#   ./build.sh test       run the launcher touch-detection tests (host sh;
#                         set NETREC_TEST_ALT_SH to also run them under
#                         busybox ash, e.g. /usr/lib/initcpio/busybox)
#   ./build.sh probe      click-wiring smoke test: taps the real UI through
#                         ui_input() and asserts screen/backend transitions
#   ./build.sh shell-probe backend test: drives backend_shell against
#                         tests/fixtures/netrec-ctl-stub.sh and asserts the
#                         Wi-Fi protocol / non-blocking polling (R18), the
#                         flash protocol/cancel/capture fixes (R22), verifies
#                         the flash fixtures against the real netrec-ctl.sh and
#                         runs the ctl misc/BCB + flash host tests
#   ./build.sh all        host and aarch64
#   ./build.sh clean
#
# The aarch64 path needs vendor/sysroot-aarch64 (Alpine v3.24 musl) and the
# extracted Arch lld package, see docs/gui-design.md "交叉编译" section.
set -euo pipefail

GUI_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$GUI_DIR"

VENDOR="$GUI_DIR/vendor"
SYSROOT="$VENDOR/sysroot-aarch64"
LLD_DIR="$VENDOR/downloads"
SHOT_DIR="${SHOT_DIR:-$GUI_DIR/../artifacts/gui-screenshots-v3}"
NPROC="$(nproc 2>/dev/null || echo 4)"

die() { echo "ERROR: $*" >&2; exit 1; }

need_fonts() {
    if ! ls src/font/ui_font_cjk_28.c >/dev/null 2>&1; then
        echo "==> generated fonts missing, running tools/gen-fonts.sh"
        bash tools/gen-fonts.sh
    fi
}

build_host() {
    need_fonts
    make -j"$NPROC" TARGET=host
}

build_aarch64() {
    need_fonts
    [ -d "$SYSROOT/usr/include" ] || die "missing $SYSROOT (Alpine musl sysroot)"
    [ -x "$LLD_DIR/usr/bin/ld.lld" ] || die "missing lld at $LLD_DIR (see docs)"
    # clang finds ld.lld through PATH; the wrapper injects liblld*.so paths
    PATH="$VENDOR/toolchain/bin:$PATH" make -j"$NPROC" TARGET=aarch64
    file bin/netrec-gui-aarch64
}

# Build a contact sheet: make_sheet <out.png> <cols> <tile_w> <tile_h> <files...>
make_sheet() {
    local out="$1" cols="$2" tw="$3" th="$4"
    shift 4
    local files=("$@")
    local n=${#files[@]}
    [ "$n" -gt 0 ] || return 0
    local inputs=() filters="" idx=0 f
    for f in "${files[@]}"; do
        inputs+=(-i "$f")
        filters+="[${idx}:v]scale=${tw}:${th}[v${idx}];"
        idx=$((idx + 1))
    done
    local layout="" stack="" i c r
    for ((i = 0; i < n; i++)); do
        c=$((i % cols))
        r=$((i / cols))
        [ -n "$layout" ] && layout+="|"
        layout+="$((c * tw))_$((r * th))"
        stack+="[v${i}]"
    done
    ffmpeg -y -loglevel error "${inputs[@]}" -filter_complex \
        "${filters}${stack}xstack=inputs=${n}:layout=${layout}:fill=0x121212" \
        -frames:v 1 "$out"
}

shots() {
    build_host
    local bmpdir="$SHOT_DIR/.bmp"
    rm -rf "$bmpdir"
    mkdir -p "$bmpdir" "$SHOT_DIR"
    echo "==> rendering deterministic screenshots"
    bin/netrec-gui-host --backend mock --shot "$bmpdir"

    if command -v ffmpeg >/dev/null 2>&1; then
        echo "==> converting BMP -> PNG with ffmpeg"
        local f out all=()
        for f in "$bmpdir"/*.bmp; do
            out="$SHOT_DIR/$(basename "${f%.bmp}").png"
            ffmpeg -y -loglevel error -i "$f" "$out"
            all+=("$f")
            echo "    $out"
        done
        # contact sheet of all 14 screens: 7 columns x 2 rows, 270x480 each
        if [ "${#all[@]}" -gt 0 ]; then
            make_sheet "$SHOT_DIR/all-screens.png" 7 270 480 "${all[@]}" \
                && echo "    $SHOT_DIR/all-screens.png"
        fi
        # dedicated Wi-Fi page sheet: 3 columns x 2 rows, 540x960 each
        local wifi=()
        for f in "$bmpdir"/*wifi-*.bmp; do
            [ -e "$f" ] && wifi+=("$f")
        done
        if [ "${#wifi[@]}" -gt 0 ]; then
            make_sheet "$SHOT_DIR/wifi-screens.png" 3 540 960 "${wifi[@]}" \
                && echo "    $SHOT_DIR/wifi-screens.png"
        fi
        rm -rf "$bmpdir"
    else
        echo "WARN: ffmpeg not found, keeping BMP files in $bmpdir"
        cp -a "$bmpdir"/*.bmp "$SHOT_DIR"/ 2>/dev/null || true
    fi
    echo "==> screenshots in $SHOT_DIR ($(ls "$SHOT_DIR"/*.png 2>/dev/null | wc -l) png)"
}

chroot_probe() {
    # The task asked for an Alpine aarch64 chroot build.  It is impossible on
    # this host without root: running aarch64 binaries needs binfmt_misc
    # registration, which requires CAP_SYS_ADMIN in the initial user namespace.
    echo "==> probing chroot + qemu-aarch64-static build path"
    if [ -d /proc/sys/fs/binfmt_misc ] && [ -e /proc/sys/fs/binfmt_misc/status ]; then
        echo "binfmt_misc present; a chroot build may be possible."
        echo "This script will not attempt it automatically; use"
        echo "  unshare -r --mount --pid --fork sh -c 'chroot rootfs /bin/sh'"
        echo "after registering qemu-aarch64 via binfmt_misc (needs host root)."
        exit 0
    fi
    echo "BLOCKED: /proc/sys/fs/binfmt_misc is not available on this host," >&2
    echo "         so qemu-aarch64-static cannot transparently exec aarch64" >&2
    echo "         toolchain children (cc1/as/ld) inside a chroot, and chroot" >&2
    echo "         itself needs root.  Use the working clang cross build:" >&2
    echo "             ./build.sh aarch64" >&2
    exit 1
}

shell_probe() {
    build_host
    local scratch rc=0
    scratch="$(mktemp -d)"
    local objs
    objs=$(find build/host -name 'backend_*.o' | tr '\n' ' ')

    echo "==> flash fixtures vs real scripts/netrec-ctl.sh"
    sh tests/fixtures/gen-flash-fixtures.sh --check

    echo "==> netrec-ctl.sh host tests (misc/BCB, flash, rollback, scan-images)"
    sh tests/test-ctl-misc.sh
    sh tests/test-ctl-flash.sh

    echo "==> building shell_wifi_probe"
    gcc -O1 -g -Iinclude -I. tests/shell_wifi_probe.c $objs \
        -o build/shell_wifi_probe
    echo "==> running shell_wifi_probe"
    NETREC_RUN="$scratch/run" build/shell_wifi_probe \
        tests/fixtures/netrec-ctl-stub.sh || rc=$?

    echo "==> building shell_flash_probe"
    gcc -O1 -g -Iinclude -I. tests/shell_flash_probe.c $objs \
        -o build/shell_flash_probe
    echo "==> running shell_flash_probe"
    NETREC_RUN="$scratch/flash" build/shell_flash_probe \
        tests/fixtures/netrec-ctl-stub.sh || rc=$?

    rm -rf "$scratch"
    return $rc
}

ctl_test() {
    echo "==> flash fixtures vs real scripts/netrec-ctl.sh"
    sh tests/fixtures/gen-flash-fixtures.sh --check
    echo "==> netrec-ctl.sh host tests"
    sh tests/test-ctl-misc.sh
    sh tests/test-ctl-flash.sh
}

probe_ui() {
    build_host
    local objs
    objs=$(find build/host -name '*.o' ! -name 'main.o' | tr '\n' ' ')
    local cflags
    cflags=$(pkg-config --cflags sdl2 2>/dev/null || true)
    local libs
    libs=$(pkg-config --libs sdl2 2>/dev/null || echo -lSDL2)
    echo "==> building ui_probe"
    gcc -O1 -g -Iinclude -I. -Ivendor/lvgl $cflags \
        -DLV_CONF_INCLUDE_SIMPLE -DLV_LVGL_H_INCLUDE_SIMPLE \
        tests/ui_probe.c $objs $libs -lm -o build/ui_probe
    echo "==> running ui_probe"
    build/ui_probe
}

run_gui() {
    build_host
    exec bin/netrec-gui-host --backend mock --platform sdl "$@"
}

test_launcher() {
    echo "==> launcher tests (shell: host sh)"
    sh tests/test-netrec-gui.sh
    if [ -n "${NETREC_TEST_ALT_SH:-}" ]; then
        echo "==> launcher tests (shell: $NETREC_TEST_ALT_SH)"
        NETREC_TEST_BB="$NETREC_TEST_ALT_SH" sh tests/test-netrec-gui.sh
    fi
}

cmd="${1:-help}"
shift || true
case "$cmd" in
    host)       build_host ;;
    aarch64)    build_aarch64 ;;
    shots)      shots ;;
    run)        run_gui "$@" ;;
    test)       test_launcher ;;
    probe)      probe_ui ;;
    shell-probe) shell_probe ;;
    ctl-test)   ctl_test ;;
    all)        build_host; build_aarch64 ;;
    chroot)     chroot_probe ;;
    clean)      make clean; rm -rf "$SHOT_DIR" ;;
    help|--help|-h)
        sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
        ;;
    *) die "unknown command: $cmd (try ./build.sh help)" ;;
esac
