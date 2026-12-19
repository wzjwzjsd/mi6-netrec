#!/bin/sh
# test-web.sh — host-side tests for netrec-web (Package B, GUI v3 Phase 2)
#
#   sh tools/nura/netrec-web/tests/test-web.sh
#
# Builds the host binary with gcc, runs the real ctl (tools/nura/gui-netrec-ctl.sh)
# against a temporary NETREC_ROOT / NETREC_RUN / NETREC_CONF fixture with fake
# system commands (reboot/dmesg/ip/iw/dd wrapper) and a fake Wi-Fi library.
# No root, no real device, no real reboot, no network interface is touched.
set -u

TESTS_DIR=$(cd "$(dirname "$0")" && pwd)
WEB_DIR=$(cd "$TESTS_DIR/.." && pwd)
REPO_DIR=$(cd "$WEB_DIR/../../.." && pwd)
CTL="$REPO_DIR/tools/nura/gui-netrec-ctl.sh"
[ -f "$CTL" ] || { echo "test-web: missing $CTL" >&2; exit 2; }

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '      %s\n' "$2"; return 0; }

eq() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3" "got [$1] want [$2]"; fi; }

body_has() {
    if grep -qF -- "$2" "$BODY" 2>/dev/null; then ok "$1"; else
        bad "$1" "missing [$2] in: $(head -c 300 "$BODY" 2>/dev/null)"
    fi
}
body_not() {
    if grep -qF -- "$2" "$BODY" 2>/dev/null; then
        bad "$1" "unexpected [$2] in: $(head -c 300 "$BODY" 2>/dev/null)"
    else ok "$1"; fi
}
hdr_has() {
    if grep -qiF -- "$2" "$HDR" 2>/dev/null; then ok "$1"; else bad "$1" "missing header [$2]"; fi
}

md5_of() { md5sum "$1" 2>/dev/null | cut -d' ' -f1; }

WORK=$(mktemp -d) || exit 1
SRV_PID=""
cleanup() {
    [ -n "$SRV_PID" ] && kill "$SRV_PID" 2>/dev/null
    [ -n "$SRV_PID" ] && wait "$SRV_PID" 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT INT TERM HUP

# ---------------------------------------------------------------------------
# build host binary
# ---------------------------------------------------------------------------
if ! make -C "$WEB_DIR" TARGET=host >"$WORK/build.log" 2>&1; then
    echo "test-web: host build failed" >&2
    tail -n 60 "$WORK/build.log" >&2
    exit 2
fi
BIN="$WEB_DIR/build/netrec-web-host"
[ -x "$BIN" ] || { echo "test-web: missing $BIN" >&2; exit 2; }

# ---------------------------------------------------------------------------
# fixture tree
# ---------------------------------------------------------------------------
ROOT="$WORK/root"
RUN="$WORK/run"
CONF="$ROOT/etc/netrec/netrec.conf"
DOCROOT="$WORK/docroot"
FAKEBIN="$WORK/bin"
COOKIE="$WORK/cookies.txt"
BODY="$WORK/last.body"
HDR="$WORK/last.hdr"
LOGFILE="$WORK/netrec-web.log"
REBOOT_LOG="$WORK/reboot.log"
DMESG_FILE="$WORK/dmesg.txt"
WIFI_LIB="$WORK/fake-wifi.sh"
SLOW_FLAG="$WORK/slow_dd.flag"
REAL_DD=$(command -v dd)

mkdir -p "$ROOT/etc/netrec" "$ROOT/dev" "$ROOT/images" "$ROOT/cache/images" \
         "$ROOT/cache/backups" "$ROOT/tmp" "$ROOT/cache" "$RUN" "$FAKEBIN" \
         "$DOCROOT/assets" "$WORK/upload"

cp "$REAL_DD" "$WORK/.unused" 2>/dev/null || true
rm -f "$WORK/.unused"

cat >"$FAKEBIN/sync" <<'EOF'
#!/bin/sh
exit 0
EOF
for _c in ip ifconfig iw; do
    printf '#!/bin/sh\nexit 0\n' >"$FAKEBIN/$_c"
done
cat >"$FAKEBIN/dmesg" <<'EOF'
#!/bin/sh
if [ -n "${FAKE_DMESG_FILE:-}" ] && [ -r "$FAKE_DMESG_FILE" ]; then
    cat "$FAKE_DMESG_FILE"
fi
exit 0
EOF
cat >"$FAKEBIN/reboot" <<'EOF'
#!/bin/sh
if [ -n "${NETREC_TEST_REBOOT_LOG:-}" ]; then
    printf '%s\n' "$*" >>"$NETREC_TEST_REBOOT_LOG"
fi
exit 0
EOF
cat >"$FAKEBIN/dd" <<EOF
#!/bin/sh
if [ -n "\${NETREC_SLOW_DD_FLAG:-}" ] && [ -f "\$NETREC_SLOW_DD_FLAG" ]; then
    case "\$*" in
        *"of="*recdev*) sleep 0.4 ;;
    esac
fi
exec "$REAL_DD" "\$@"
EOF
chmod +x "$FAKEBIN"/sync "$FAKEBIN"/ip "$FAKEBIN"/ifconfig "$FAKEBIN"/iw \
         "$FAKEBIN"/dmesg "$FAKEBIN"/reboot "$FAKEBIN"/dd

cat >"$WIFI_LIB" <<'EOF'
wifi_scan() {
    printf 'wifi|TestAP|-45|85|WPA2|2437|0\n'
    printf 'wifi|OtherOpen|-70|60|OPEN|2412|0\n'
    printf 'wifi-scan|done|count=2\n'
    return 0
}
wifi_status() {
    printf 'wifi-status|connected=0|ssid=|ip=|gw=|signal=0\n'
    return 0
}
wifi_connect() {
    printf 'wifi-connect|ok|ssid=%s|ip=192.168.2.240|reboot=0\n' "${1:-}"
    return 0
}
wifi_disconnect() {
    printf 'wifi-disconnect|ok|reboot=1\n'
    return 0
}
EOF

printf '314159\n' >"$ROOT/cache/nura-ssh-code.txt"
printf 'boot ok\nwifi token=supersecret123 password=hunter2\n' >"$ROOT/tmp/netrec.log"
printf 'gui started\n' >"$ROOT/cache/nura-gui.log"
cat >"$DMESG_FILE" <<'EOF'
[    1.000000] wlan0: firmware error mac aa:bb:cc:dd:ee:ff token=abc123
[    1.100000] ordinary info line
EOF

cat >"$DOCROOT/login.html" <<'EOF'
<!doctype html><html><head><title>NetRec Login</title></head><body><h1>NetRec Login Page</h1></body></html>
EOF
cat >"$DOCROOT/index.html" <<'EOF'
<!doctype html><html><head><title>NetRec Dashboard</title></head><body><h1>NetRec Dashboard</h1></body></html>
EOF
cat >"$DOCROOT/assets/app.js" <<'EOF'
console.log("netrec-asset-ok");
EOF
printf 'TOPSECRET-OUTSIDE-DOCROOT\n' >"$WORK/secret.txt"

# partition images / devices
mk_bootimg() { # path [total]
    _bi_path=$1
    _bi_total=${2:-12288}
    python3 - "$_bi_path" "$_bi_total" <<'PY'
import struct, sys
path = sys.argv[1]
total = int(sys.argv[2])
k, r, pg, hv = 4096, 4096, 4096, 0
need = pg + ((k + pg - 1) // pg * pg) + ((r + pg - 1) // pg * pg)
hdr = b'ANDROID!' + struct.pack('<10I', k, 0, r, 0, 0, 0, 0, pg, hv, 0)
with open(path, 'wb') as f:
    f.write(hdr)
    if total > len(hdr):
        f.truncate(total)
PY
}
mk_bootimg "$ROOT/cache/images/existing.img" 12288
head -c 12288 /dev/zero >"$ROOT/cache/images/badimg.img"
mk_bootimg "$ROOT/cache/images/big.img" 41943040

python3 - "$ROOT/dev/bootdev" "$ROOT/dev/sysdev" <<'PY'
import sys
with open(sys.argv[1], 'wb') as f:
    f.write(bytes((i * 7 + 3) & 255 for i in range(65536)))
with open(sys.argv[2], 'wb') as f:
    f.write(bytes(range(256)) * 20480)  # 5 MiB
PY
python3 - "$ROOT/dev/recdev" "$ROOT/dev/miscdev" <<'PY'
import sys
open(sys.argv[1], 'wb').truncate(41943040)  # 40 MiB sparse
open(sys.argv[2], 'wb').truncate(4194304)   # 4 MiB sparse
PY

cat >"$CONF" <<EOF
MODE=recovery
DEVICE="Xiaomi Mi 6 (sagit)"
TARGET_PART=recovery
TARGET_PART_DEV=$ROOT/dev/recdev
BOOT_PART_DEV=$ROOT/dev/bootdev
RECOVERY_PART_DEV=$ROOT/dev/recdev
SYSTEM_PART_DEV=$ROOT/dev/sysdev
MISC_PART_DEV=$ROOT/dev/miscdev
IMAGES_DIRS="/cache/images /images"
ROLLBACK_IMG="/cache/recovery-orig.img"
BACKUP_DIR="/cache/backups"
UI_CONF="/cache/netrec-ui.conf"
SSH_PORT=22
SSH_PORTS="22 2222"
WEB_PORT=8080
ADB_PORT=5555
PREFLASH_SNAPSHOT=0
STREAM_TTL=300
VERSION="3.0-test"
BUILD="2026-12-17-test"
GIT_HASH="abc123"
GUI_VERSION="3.0-test"
EOF

# pick a free local port
PORT=$(python3 - <<'PY'
import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
PY
)
BASE="http://127.0.0.1:$PORT"

export NETREC_ROOT="$ROOT" NETREC_RUN="$RUN" NETREC_CONF="$CONF"
export NETREC_DEVS_FILE="$ROOT/no-devs" NETREC_SYS_BLOCK="$ROOT/no-sys"
export NETREC_MISC_FALLBACK="/nonexistent/misc"
export NETREC_CACHE_FREE_OVERRIDE=1073741824
export NETREC_WIFI_LIB="$WIFI_LIB"
export FAKE_DMESG_FILE="$DMESG_FILE"
export NETREC_TEST_REBOOT_LOG="$REBOOT_LOG"
MEMINFO="$WORK/meminfo"
printf 'MemAvailable:    8388608 kB\n' >"$MEMINFO"
export NETREC_MEMINFO="$MEMINFO"
export NETREC_SLOW_DD_FLAG="$SLOW_FLAG"
export PATH="$FAKEBIN:$PATH"

# ---------------------------------------------------------------------------
# start server
# ---------------------------------------------------------------------------
"$BIN" --port "$PORT" --root "$DOCROOT" --ctl "$CTL" --log "$LOGFILE" \
    >"$WORK/server.out" 2>"$WORK/server.err" &
SRV_PID=$!

ready=0
_i=0
while [ "$_i" -lt 100 ]; do
    _code=$(curl -s -m 2 -o /dev/null -w '%{http_code}' "$BASE/api/session" 2>/dev/null || true)
    if [ "$_code" = "200" ]; then ready=1; break; fi
    if ! kill -0 "$SRV_PID" 2>/dev/null; then break; fi
    sleep 0.05
    _i=$((_i + 1))
done
if [ "$ready" != "1" ]; then
    echo "test-web: server failed to start" >&2
    cat "$WORK/server.err" >&2
    exit 2
fi
ok "server starts and answers /api/session"

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------
LAST_CODE=""
api() { # api <method> <path> <json|-|@file> [curl extra args...]
    _m=$1; _p=$2; _d=$3; shift 3
    if [ "$_d" = "-" ]; then
        LAST_CODE=$(curl -sS -m 30 -X "$_m" -b "$COOKIE" -D "$HDR" -o "$BODY" \
            -w '%{http_code}' "$@" "$BASE$_p" 2>/dev/null) || LAST_CODE="000"
    elif [ "${_d#@}" != "$_d" ]; then
        LAST_CODE=$(curl -sS -m 30 -X "$_m" -b "$COOKIE" -D "$HDR" -o "$BODY" \
            -w '%{http_code}' -H 'Content-Type: application/octet-stream' \
            -H 'Expect: 100-continue' --data-binary "$_d" "$@" "$BASE$_p" 2>/dev/null) || LAST_CODE="000"
    else
        LAST_CODE=$(curl -sS -m 30 -X "$_m" -b "$COOKIE" -D "$HDR" -o "$BODY" \
            -w '%{http_code}' -H 'Content-Type: application/json' \
            --data-binary "$_d" "$@" "$BASE$_p" 2>/dev/null) || LAST_CODE="000"
    fi
}
api_noauth() { # api_noauth <method> <path> <json|-> [curl extra args...]
    _m=$1; _p=$2; _d=$3; shift 3
    if [ "$_d" = "-" ]; then
        LAST_CODE=$(curl -sS -m 30 -X "$_m" -D "$HDR" -o "$BODY" \
            -w '%{http_code}' "$@" "$BASE$_p" 2>/dev/null) || LAST_CODE="000"
    else
        LAST_CODE=$(curl -sS -m 30 -X "$_m" -D "$HDR" -o "$BODY" \
            -w '%{http_code}' -H 'Content-Type: application/json' \
            --data-binary "$_d" "$@" "$BASE$_p" 2>/dev/null) || LAST_CODE="000"
    fi
}
curl_code() { # curl_code <curl args...> (bare request, output to BODY/HDR)
    LAST_CODE=$(curl -sS -m 30 -D "$HDR" -o "$BODY" -w '%{http_code}' "$@" 2>/dev/null) || LAST_CODE="000"
}
expect_code() {
    if [ "$LAST_CODE" = "$2" ]; then ok "$1"; else
        bad "$1" "got [$LAST_CODE] want [$2] body: $(head -c 240 "$BODY" 2>/dev/null)"
    fi
}

wait_contains() { # wait_contains <path> <needle> [tries]
    _wc_path=$1; _wc_needle=$2; _wc_tries=${3:-120}; _wc_i=0
    while [ "$_wc_i" -lt "$_wc_tries" ]; do
        _wc_code=$(curl -s -m 10 -b "$COOKIE" -o "$BODY" -w '%{http_code}' "$BASE$_wc_path" 2>/dev/null || true)
        if [ "$_wc_code" = "200" ] && grep -qF -- "$_wc_needle" "$BODY" 2>/dev/null; then
            return 0
        fi
        sleep 0.1 2>/dev/null || sleep 1
        _wc_i=$((_wc_i + 1))
    done
    return 1
}
wait_lock_idle() { # wait for lock.state idle via /api/status
    _wl_i=0
    while [ "$_wl_i" -lt 100 ]; do
        _wl_code=$(curl -s -m 10 -b "$COOKIE" -o "$BODY" -w '%{http_code}' "$BASE/api/status" 2>/dev/null || true)
        if [ "$_wl_code" = "200" ] && grep -qF '"lock":{"state":"idle"' "$BODY" 2>/dev/null; then
            return 0
        fi
        sleep 0.1 2>/dev/null || sleep 1
        _wl_i=$((_wl_i + 1))
    done
    return 1
}
put_lock() { # put_lock <owner> <op> <opid> <pid> [image] [target] [message]
    mkdir -p "$RUN/lock.d"
    {
        printf 'owner=%s\n' "$1"
        printf 'op=%s\n' "$2"
        printf 'opid=%s\n' "$3"
        printf 'pid=%s\n' "$4"
        printf 'start=%s\n' "$(date +%s)"
        printf 'image=%s\n' "${5:-}"
        printf 'target=%s\n' "${6:-}"
        printf 'partition=%s\n' "${6:-}"
        printf 'message=%s\n' "${7:-}"
    } >"$RUN/lock.d/info"
    cp "$RUN/lock.d/info" "$RUN/lock.info"
}
clear_lock() { rm -rf "$RUN/lock.d" "$RUN/lock.info"; }
resize_recdev() {
    python3 - "$ROOT/dev/recdev" <<'PY'
import sys
with open(sys.argv[1], 'r+b') as f:
    f.truncate(41943040)
PY
}
raw_http() { # raw_http <mode> [cookie]
    python3 - "$PORT" "$1" "${2:-}" <<'PY'
import socket, sys
port = int(sys.argv[1]); mode = sys.argv[2]
cookie = sys.argv[3] if len(sys.argv) > 3 else ""
if mode == "nohost":
    req = b"GET /api/session HTTP/1.1\r\nConnection: close\r\n\r\n"
elif mode == "badline":
    req = b"BOGUS / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"
elif mode == "missing_cl":
    req = ("POST /api/images/upload?name=rawup.img HTTP/1.1\r\n"
           "Host: 127.0.0.1\r\nCookie: netrec_session=%s\r\n"
           "Content-Type: application/octet-stream\r\nConnection: close\r\n\r\n" % cookie).encode()
elif mode == "abort_upload":
    req = ("POST /api/images/upload?name=aborted.img HTTP/1.1\r\n"
           "Host: 127.0.0.1\r\nCookie: netrec_session=%s\r\n"
           "Content-Type: application/octet-stream\r\nContent-Length: 1000000\r\n"
           "Connection: close\r\n\r\n" % cookie).encode() + b"A" * 1000
    s = socket.create_connection(("127.0.0.1", port), timeout=5)
    s.sendall(req)
    s.close()
    print("closed")
    sys.exit(0)
else:
    sys.exit(1)
s = socket.create_connection(("127.0.0.1", port), timeout=5)
s.sendall(req)
s.settimeout(6)
out = b""
while True:
    try:
        chunk = s.recv(4096)
    except socket.timeout:
        break
    if not chunk:
        break
    out += chunk
s.close()
sys.stdout.write(out.decode("latin1", "replace"))
PY
}

# ===========================================================================
# 1) static pages, path traversal, malformed requests, Origin check
# ===========================================================================
curl_code "$BASE/"
expect_code "unauth GET / redirects" 302
hdr_has "unauth GET / Location /login" "Location: /login"

curl_code "$BASE/login"
expect_code "GET /login serves login page" 200
body_has "login page content" "NetRec Login Page"
hdr_has "login Content-Type html" "Content-Type: text/html"
hdr_has "static nosniff header" "X-Content-Type-Options: nosniff"
hdr_has "static referrer header" "Referrer-Policy: no-referrer"
hdr_has "static Cache-Control no-cache" "Cache-Control: no-cache"

LAST_CODE=$(curl -sS -m 10 -I -o /dev/null -w '%{http_code}' "$BASE/login" 2>/dev/null) || LAST_CODE="000"
expect_code "HEAD /login 200" 200

curl_code "$BASE/assets/app.js"
expect_code "GET /assets/app.js public" 200
body_has "asset content" "netrec-asset-ok"
hdr_has "asset Content-Type js" "Content-Type: application/javascript"

curl_code "$BASE/"
expect_code "unauth GET / (after login page check) still 302" 302

curl_code --path-as-is "$BASE/../secret.txt"
expect_code "path traversal /../secret.txt rejected" 400
body_not "traversal does not leak secret" "TOPSECRET"

curl_code --path-as-is "$BASE/assets/%2e%2e/%2e%2e/etc/passwd"
expect_code "encoded traversal rejected" 400
body_not "encoded traversal does not leak passwd" "root:"

curl_code --path-as-is "$BASE/assets/%ZZ.js"
expect_code "bad percent encoding rejected" 400

curl_code --path-as-is "$BASE/assets/%5c..%5csecret.txt"
expect_code "backslash path rejected" 400

RAW=$(raw_http nohost)
case "$RAW" in *" 400 "*) ok "missing Host rejected 400" ;; *) bad "missing Host rejected 400" "$(printf '%s' "$RAW" | head -c 120)" ;; esac
RAW=$(raw_http badline)
case "$RAW" in *" 400 "*) ok "malformed request line rejected 400" ;; *) bad "malformed request line rejected 400" "$(printf '%s' "$RAW" | head -c 120)" ;; esac

# Origin check (evil origin -> 403 before JSON parsing)
api_noauth POST /api/session '{"pin":"314159"}' -H 'Origin: http://evil.example'
expect_code "cross-origin POST session rejected 403" 403
body_has "cross-origin error forbidden" '"error":"forbidden"'

# same-origin allowed (correct pin gives 200; not stored in cookie jar)
api_noauth POST /api/session '{"pin":"314159"}' -H "Origin: $BASE"
expect_code "same-origin POST session allowed" 200
hdr_has "session Set-Cookie HttpOnly" "HttpOnly"
hdr_has "session Set-Cookie SameSite=Strict" "SameSite=Strict"
hdr_has "session Set-Cookie Path=/" "Path=/"
hdr_has "API Cache-Control no-store" "Cache-Control: no-store"
hdr_has "API nosniff" "X-Content-Type-Options: nosniff"
hdr_has "API referrer" "Referrer-Policy: no-referrer"

# ===========================================================================
# 2) authentication / session / rate limit
# ===========================================================================
api_noauth GET /api/status -
expect_code "unauth GET /api/status 401" 401
body_has "unauth error unauthorized" '"error":"unauthorized"'
api_noauth GET /api/version -
expect_code "unauth GET /api/version 401" 401
api_noauth GET /api/backups/stream?token=abc -
expect_code "unauth stream download 401" 401

api_noauth POST /api/session '{"pin":'
expect_code "malformed session JSON 400" 400
api_noauth POST /api/session '{}'
expect_code "session missing pin 400" 400

rm -f "$COOKIE"
_pi=1
while [ "$_pi" -le 4 ]; do
    _rem=$((5 - _pi))
    api_noauth POST /api/session '{"pin":"000000"}'
    expect_code "wrong PIN attempt $_pi -> 401" 401
    body_has "wrong PIN remaining $_rem" "\"remaining\":$_rem"
    _pi=$((_pi + 1))
done
api_noauth POST /api/session '{"pin":"314159"}' -c "$COOKIE"
expect_code "correct PIN login 200" 200
body_has "login response authenticated" '"authenticated":true'
hdr_has "login Set-Cookie HttpOnly" "HttpOnly"
hdr_has "login Set-Cookie SameSite=Strict" "SameSite=Strict"
SID=$(awk '$6=="netrec_session"{print $7}' "$COOKIE" | tail -n 1)
if [ "${#SID}" -ge 32 ]; then ok "session cookie >=128bit random (len ${#SID})"; else bad "session cookie >=128bit random" "sid len ${#SID}"; fi

api GET /api/session -
expect_code "authenticated GET /api/session 200" 200
body_has "session expired info" '"authenticated":true'

code=$(curl -sS -m 10 -H 'Cookie: netrec_session=deadbeefdeadbeef' -o "$BODY" -w '%{http_code}' "$BASE/api/status")
eq "$code" "401" "bogus cookie rejected 401"

api DELETE /api/session -
expect_code "DELETE /api/session 200" 200
api GET /api/status -
expect_code "old cookie rejected after logout" 401
api_noauth POST /api/session '{"pin":"314159"}' -c "$COOKIE"
expect_code "login again after logout 200" 200
SID=$(awk '$6=="netrec_session"{print $7}' "$COOKIE" | tail -n 1)

# 5 failed attempts -> cooldown 429 (existing session still valid)
_pi=1
while [ "$_pi" -le 4 ]; do
    _rem=$((5 - _pi))
    api_noauth POST /api/session '{"pin":"111111"}'
    expect_code "rate attempt $_pi -> 401" 401
    body_has "rate remaining $_rem" "\"remaining\":$_rem"
    _pi=$((_pi + 1))
done
api_noauth POST /api/session '{"pin":"111111"}'
expect_code "5th wrong PIN -> 429 rate limited" 429
body_has "rate limited error" '"error":"rate-limited"'
body_has "rate limited retry_after" '"retry_after":30'
hdr_has "429 Retry-After header" "Retry-After:"
api_noauth POST /api/session '{"pin":"314159"}'
expect_code "login during cooldown -> 429" 429
api GET /api/status -
expect_code "existing session still valid during PIN cooldown" 200

# ===========================================================================
# 3) status / version / prefs
# ===========================================================================
api GET /api/status -
expect_code "GET /api/status 200" 200
body_has "status device sanitized" '"device":"Android 设备"'
body_not "status hides Xiaomi/sagit" "Xiaomi"
body_not "status hides sagit" "sagit"
body_not "status hides SSH_CODE field" "SSH_CODE"
body_not "status hides PIN value" "314159"
body_not "status hides adb" "adb"
body_not "status hides ADB uppercase" "ADB"
body_has "status version" '"version":"3.0-test"'
body_has "status build" '"build":"2026-12-17-test"'
body_has "status git" '"git":"abc123"'
body_has "status services ssh_ports" '"ssh_ports":[22,2222]'
body_has "status storage cache_free" '"cache_free":1073741824'
body_has "status lock idle" '"lock":{"state":"idle"'
body_has "status flash state" '"flash":{"state":'
body_has "status backup state" '"backup":{"state":'
body_has "status restore state" '"restore":{"state":'
body_has "status stock_backup" '"stock_backup":{"available":false'

api GET /api/version -
expect_code "GET /api/version 200" 200
body_has "version endpoint git" '"git":"abc123"'
body_has "version endpoint device sanitized" '"device":"Android 设备"'
body_not "version hides Xiaomi" "Xiaomi"

api GET /api/prefs -
expect_code "GET /api/prefs default" 200
body_has "prefs default theme" '"theme":"dark"'
body_has "prefs default lang" '"lang":"zh"'
api PUT /api/prefs '{"theme":"light","lang":"en"}'
expect_code "PUT /api/prefs 200" 200
body_has "prefs updated theme" '"theme":"light"'
body_has "prefs updated lang" '"lang":"en"'
api PUT /api/prefs '{"theme":"blue"}'
expect_code "PUT /api/prefs invalid value 400" 400
api GET /api/prefs -
body_has "prefs persisted after invalid" '"theme":"light"'

api GET / -
expect_code "authenticated GET / 200" 200
body_has "authenticated / serves dashboard" "NetRec Dashboard"

# ===========================================================================
# 4) lock busy (423) surface
# ===========================================================================
# make sure files exist for delete/restore checks
cp "$ROOT/cache/images/existing.img" "$ROOT/cache/images/locked.img"
cp "$ROOT/cache/images/existing.img" "$ROOT/cache/backups/locked.img"
put_lock gui flash op-livetest "$$" existing.img recovery "测试锁占用"

api GET /api/status -
body_has "status exposes lock state flash" '"lock":{"state":"flash"'
body_has "status lock owner gui" '"owner":"gui"'

api DELETE /api/images/locked.img -
expect_code "image delete while locked 423" 423
body_has "image delete 423 lock error" '"error":"lock-busy"'
body_has "image delete 423 lock owner" '"owner":"gui"'
body_has "image delete 423 lock op" '"op":"flash"'
body_has "image delete 423 lock message" '"message":"设备端正在执行刷写操作"'

api DELETE /api/backups/locked.img -
expect_code "backup delete while locked 423" 423
body_has "backup delete 423 lock object" '"lock":{'

api POST /api/backups '{"partition":"boot","dest":"cache","name":"locked-bk.img"}'
expect_code "backup start while locked 423" 423
body_has "backup start lock error" '"error":"lock-busy"'

api POST /api/flash/start '{"image":"existing.img","target":"recovery","mode":"dryrun"}'
expect_code "flash start while locked 423" 423
body_has "flash start lock error" '"error":"lock-busy"'

api POST /api/flash/cancel -
expect_code "flash cancel non-web owner 423" 423
body_has "flash cancel lock owner 423" '"error":"lock-busy"'

api POST /api/wifi/connect '{"ssid":"TestAP","security":"WPA2","psk":"secret123","confirm":true}'
expect_code "wifi connect while locked 423" 423
body_has "wifi connect lock error" '"error":"lock-busy"'

api POST /api/reboot '{"confirm":true,"target":"system"}'
expect_code "reboot while locked 423" 423
body_has "reboot lock error" '"error":"lock-busy"'
if [ ! -f "$REBOOT_LOG" ]; then ok "reboot not executed while locked"; else bad "reboot not executed while locked" "reboot log exists"; fi

api POST /api/backups/locked.img/restore '{"partition":"recovery","confirm":true}'
expect_code "restore start while locked 423" 423
body_has "restore lock error" '"error":"lock-busy"'

# upload while locked (use larger payload with Expect so server can reject before body)
_pay="$WORK/upload/wait.bin"
python3 - "$_pay" <<'PY'
import sys
open(sys.argv[1], 'wb').write(b'L' * 200000)
PY
api POST "/api/images/upload?name=lockednew.img" "@$_pay"
expect_code "upload while locked 423" 423
body_has "upload lock error" '"error":"lock-busy"'

clear_lock
api GET /api/status -
body_has "lock idle after clear" '"lock":{"state":"idle"'

# ===========================================================================
# 5) Wi-Fi endpoints (fake backend)
# ===========================================================================
api GET /api/wifi -
expect_code "GET /api/wifi 200" 200
body_has "wifi response has connected" '"connected":'
api POST /api/wifi/scan -
expect_code "POST /api/wifi/scan 200" 200
body_has "wifi scan count" '"count":2'
body_has "wifi scan SSID" '"ssid":"TestAP"'
body_has "wifi scan security" '"security":"WPA2"'
api POST /api/wifi/connect '{"ssid":"TestAP","security":"WPA2","psk":"secret123"}'
expect_code "wifi connect without confirm 400" 400
body_has "wifi connect confirm-required" '"error":"confirm-required"'
api POST /api/wifi/connect '{"ssid":"TestAP","security":"WPA2","psk":"secret123","confirm":true}'
expect_code "wifi connect with confirm 200" 200
body_has "wifi connect ok" '"ok":true'
body_has "wifi connect ssid" '"ssid":"TestAP"'
api POST /api/wifi/disconnect '{}'
expect_code "wifi disconnect without confirm 400" 400
api POST /api/wifi/disconnect '{"confirm":true}'
expect_code "wifi disconnect with confirm 200" 200
body_has "wifi disconnect reboot flag" '"reboot":true'

# ===========================================================================
# 6) images list / download / upload / overwrite / delete
# ===========================================================================
api GET /api/images -
expect_code "GET /api/images 200" 200
body_has "images list existing" '"name":"existing.img"'
body_has "images list source cache" '"source":"cache"'
EX_MD5=$(md5_of "$ROOT/cache/images/existing.img")

curl_code -b "$COOKIE" "$BASE/api/images/existing.img/download"
expect_code "GET image download 200" 200
hdr_has "image download disposition" "Content-Disposition: attachment"
hdr_has "image download md5 header" "X-Netrec-Md5: $EX_MD5"
if cmp -s "$BODY" "$ROOT/cache/images/existing.img"; then ok "image download bytes match"; else bad "image download bytes match"; fi

# invalid names
api POST "/api/images/upload?name=bad.txt" "@$_pay"
expect_code "upload bad extension 400" 400
body_has "upload bad extension error" '"error":"bad-name"'
api POST "/api/images/upload?name=..%2Fevil.img" "@$_pay"
expect_code "upload traversal name rejected 400" 400
api POST "/api/images/upload?name=noimg" "@$_pay"
expect_code "upload missing .img suffix 400" 400

# missing Content-Length (raw)
RAW=$(raw_http missing_cl "$SID")
case "$RAW" in
    *" 400 "*length-required*) ok "upload missing Content-Length 400" ;;
    *) bad "upload missing Content-Length 400" "$(printf '%s' "$RAW" | head -c 160)" ;;
esac

# chunked rejected
code=$(curl -sS -m 20 -b "$COOKIE" -H 'Transfer-Encoding: chunked' \
    -H 'Content-Type: application/octet-stream' --data-binary "@$_pay" \
    -o "$BODY" -w '%{http_code}' "$BASE/api/images/upload?name=chunked.img" 2>/dev/null)
eq "$code" "400" "chunked upload rejected 400"
body_has "chunked upload error" '"error":"chunked-not-supported"'

# empty upload -> 400 empty
code=$(curl -sS -m 20 -b "$COOKIE" -X POST -H 'Content-Length: 0' \
    -o "$BODY" -w '%{http_code}' "$BASE/api/images/upload?name=empty.img" 2>/dev/null)
eq "$code" "400" "empty upload rejected 400"
body_has "empty upload error" '"error":"empty"'

# aborted upload cleans up temp file
RAW=$(raw_http abort_upload "$SID")
sleep 0.2
if ls "$ROOT/cache/images"/.upload-* >/dev/null 2>&1; then bad "aborted upload cleaned temp file"; else ok "aborted upload cleaned temp file"; fi
if [ ! -e "$ROOT/cache/images/aborted.img" ]; then ok "aborted upload left no image"; else bad "aborted upload left no image"; fi

# successful upload
_src="$WORK/upload/up1.bin"
python3 - "$_src" <<'PY'
import sys
open(sys.argv[1], 'wb').write(bytes((i * 13 + 7) & 255 for i in range(150000)))
PY
SRC_MD5=$(md5_of "$_src")
api POST "/api/images/upload?name=newimg.img" "@$_src"
expect_code "upload new image 200" 200
body_has "upload response md5" "\"md5\":\"$SRC_MD5\""
body_has "upload response name" '"name":"newimg.img"'
if cmp -s "$_src" "$ROOT/cache/images/newimg.img"; then ok "uploaded file content matches"; else bad "uploaded file content matches"; fi
if ls "$ROOT/cache/images"/.upload-* >/dev/null 2>&1; then bad "no leftover upload temp file"; else ok "no leftover upload temp file"; fi

# dest=ram upload -> /images (RAM backed, large-image path)
_ram_src="$WORK/upload/ram1.bin"
python3 - "$_ram_src" <<'INNER_PY'
import sys
open(sys.argv[1], 'wb').write(bytes((i * 5 + 1) & 255 for i in range(120000)))
INNER_PY
RAM_MD5=$(md5_of "$_ram_src")
api POST "/api/images/upload?name=ramimg.img&dest=ram" "@$_ram_src"
expect_code "upload to ram 200" 200
body_has "upload ram response md5" "\"md5\":\"$RAM_MD5\""
body_has "upload ram response source" '"source":"ram"'
if cmp -s "$_ram_src" "$ROOT/images/ramimg.img"; then ok "ram upload file content matches"; else bad "ram upload file content matches"; fi
api POST "/api/images/upload?name=badram.img&dest=bad" "@$_ram_src"
expect_code "upload bad dest 400" 400
body_has "upload bad dest error" '"error":"bad-dest"'
# no-memory guard: tiny MemAvailable must reject a larger RAM upload
printf 'MemAvailable:    1024 kB\n' >"$MEMINFO"
_big_ram="$WORK/upload/big.bin"
python3 - "$_big_ram" <<'INNER_PY'
import sys
open(sys.argv[1], 'wb').write(b'z' * (2 * 1024 * 1024))
INNER_PY
api POST "/api/images/upload?name=bigram.img&dest=ram" "@$_big_ram"
expect_code "upload ram no-memory 409" 409
body_has "upload ram no-memory error" '"error":"no-memory"'
printf 'MemAvailable:    8388608 kB\n' >"$MEMINFO"

# overwrite=0 on existing -> 409 exists, content preserved
api POST "/api/images/upload?name=newimg.img&overwrite=0" "@$_src"
expect_code "upload existing overwrite=0 -> 409" 409
body_has "upload exists error" '"error":"exists"'

# overwrite=1 with new content
_src2="$WORK/upload/up2.bin"
python3 - "$_src2" <<'PY'
import sys
open(sys.argv[1], 'wb').write(bytes((i * 3 + 1) & 255 for i in range(80000)))
PY
SRC2_MD5=$(md5_of "$_src2")
api POST "/api/images/upload?name=newimg.img&overwrite=1" "@$_src2"
expect_code "upload existing overwrite=1 200" 200
body_has "overwrite response md5" "\"md5\":\"$SRC2_MD5\""
if cmp -s "$_src2" "$ROOT/cache/images/newimg.img"; then ok "overwrite content updated"; else bad "overwrite content updated"; fi

# small overwrite=0 existing (no Expect header behavior) still returns 409
_small="$WORK/upload/small.bin"
python3 - "$_small" <<'PY'
import sys
open(sys.argv[1], 'wb').write(b'x' * 64)
PY
code=$(curl -sS -m 20 -b "$COOKIE" -H 'Content-Type: application/octet-stream' \
    --data-binary "@$_small" -o "$BODY" -w '%{http_code}' \
    "$BASE/api/images/upload?name=newimg.img&overwrite=0" 2>/dev/null)
eq "$code" "409" "small upload existing overwrite=0 -> 409"
body_has "small overwrite=0 exists error" '"error":"exists"'
if cmp -s "$_src2" "$ROOT/cache/images/newimg.img"; then ok "small rejected upload left file intact"; else bad "small rejected upload left file intact"; fi

# delete uploaded image
api DELETE /api/images/newimg.img -
expect_code "DELETE uploaded image 200" 200
if [ ! -e "$ROOT/cache/images/newimg.img" ]; then ok "uploaded image removed"; else bad "uploaded image removed"; fi
api GET /api/images/newimg.img/download -
expect_code "deleted image download 404" 404
api DELETE /api/images/newimg.img -
expect_code "delete missing image 404" 404

# ===========================================================================
# 7) flash check / start / cancel / status
# ===========================================================================
api POST /api/flash/check '{"image":"existing.img","target":"recovery"}'
expect_code "flash check valid bootimg 200" 200
body_has "flash check ok true" '"ok":true'
body_has "flash check bootimg true" '"bootimg":true'
body_has "flash check md5" "\"md5\":\"$EX_MD5\""
api POST /api/flash/check '{"image":"badimg.img","target":"recovery"}'
expect_code "flash check bad bootimg 400" 400
body_has "flash check bad bootimg error" '"error":"bad-bootimg"'
api POST /api/flash/check '{"image":"missing.img","target":"recovery"}'
expect_code "flash check missing image 404" 404
api POST /api/flash/check '{"image":"existing.img","target":"userdata"}'
expect_code "flash check bad target 400" 400

api POST /api/flash/start '{"image":"existing.img","target":"recovery","mode":"dryrun"}'
expect_code "flash start dryrun 200" 200
body_has "flash start dryrun opid" '"opid":'
body_has "flash start dryrun flag" '"dryrun":true'
if wait_contains /api/flash/status '"state":"done"' 80; then ok "flash dryrun reaches done"; else bad "flash dryrun reaches done"; fi
api GET /api/flash/status -
body_has "flash dryrun simulated" '"simulated":true'
body_has "flash dryrun percent 100" '"percent":100'
if wait_lock_idle; then ok "flash dryrun released lock"; else bad "flash dryrun released lock"; fi

api POST /api/flash/start '{"image":"existing.img","target":"recovery","mode":"real"}'
expect_code "flash real missing confirm 400" 400
body_has "flash real confirm-required" '"error":"confirm-required"'
api POST /api/flash/start '{"image":"existing.img","target":"system","mode":"real","confirm":true}'
expect_code "flash system real missing danger_ack 400" 400
body_has "flash system danger-ack-required" '"error":"danger-ack-required"'
api POST /api/flash/start '{"image":"existing.img","target":"recovery","mode":"real","confirm":true}'
expect_code "flash start real recovery 200" 200
if wait_contains /api/flash/status '"state":"done"' 100; then ok "flash real reaches done"; else bad "flash real reaches done"; fi
api GET /api/flash/status -
body_has "flash real verify_md5" "\"verify_md5\":\"$EX_MD5\""
body_has "flash real done message" '写入完成（已回读校验）'
head -c 12288 "$ROOT/dev/recdev" >"$WORK/recdev.head"
if cmp -s "$ROOT/cache/images/existing.img" "$WORK/recdev.head"; then ok "flash real wrote image bytes to recovery dev"; else bad "flash real wrote image bytes to recovery dev"; fi
if wait_lock_idle; then ok "flash real released lock"; else bad "flash real released lock"; fi
resize_recdev

api POST /api/flash/cancel -
expect_code "flash cancel when idle 409" 409
body_has "flash cancel idle error" '"error":"not-busy"'

api POST /api/flash/start '{"image":"big.img","target":"recovery","mode":"dryrun"}'
expect_code "flash start big dryrun 200" 200
api POST /api/flash/cancel -
expect_code "flash cancel active web job 200" 200
body_has "flash cancel state cancelled" '"state":"cancelled"'
body_has "flash cancel message" '已中止'
if wait_lock_idle; then ok "flash cancel released lock"; else bad "flash cancel released lock"; fi

# ===========================================================================
# 8) backups: cache mode
# ===========================================================================
api POST /api/backups '{"partition":"system","dest":"cache"}'
expect_code "backup system+cache rejected 400" 400
body_has "backup system+cache stream-only" '"error":"stream-only"'
api POST /api/backups '{"partition":"userdata","dest":"cache"}'
expect_code "backup bad partition 400" 400
api POST /api/backups '{"partition":"boot","dest":"cache","name":"bad.txt"}'
expect_code "backup bad name 400" 400

api POST /api/backups '{"partition":"boot","dest":"cache","name":"boot-test.img"}'
expect_code "backup boot cache start 200" 200
body_has "backup cache start ok" '"ok":true'
body_has "backup cache start state" '"state":"running"'
body_has "backup cache name" '"name":"boot-test.img"'
if wait_contains /api/backup/status '"state":"done"' 100; then ok "backup cache reaches done"; else bad "backup cache reaches done"; fi
BOOT_MD5=$(md5_of "$ROOT/dev/bootdev")
api GET /api/backup/status -
body_has "backup cache status md5" "\"md5\":\"$BOOT_MD5\""
body_has "backup cache status name" '"name":"boot-test.img"'
if cmp -s "$ROOT/dev/bootdev" "$ROOT/cache/backups/boot-test.img"; then ok "backup cache content matches bootdev"; else bad "backup cache content matches bootdev"; fi
if wait_lock_idle; then ok "backup cache released lock"; else bad "backup cache released lock"; fi

api GET /api/backups -
expect_code "GET /api/backups 200" 200
body_has "backups list contains boot-test" '"name":"boot-test.img"'
body_has "backups list partition boot" '"partition":"boot"'
body_has "backups list md5" "\"md5\":\"$BOOT_MD5\""
body_has "backups list stock false" '"stock":false'

curl_code -b "$COOKIE" "$BASE/api/backups/boot-test.img/download"
expect_code "GET backup download 200" 200
hdr_has "backup download disposition" 'Content-Disposition: attachment; filename="boot-test.img"'
hdr_has "backup download md5 header" "X-Netrec-Md5: $BOOT_MD5"
if cmp -s "$BODY" "$ROOT/dev/bootdev"; then ok "backup download bytes match"; else bad "backup download bytes match"; fi

api POST /api/backups '{"partition":"boot","dest":"cache","name":"boot-test.img"}'
expect_code "backup existing name no overwrite 409" 409
body_has "backup exists error" '"error":"exists"'
api POST /api/backups '{"partition":"boot","dest":"cache","name":"boot-test.img","overwrite":true}'
expect_code "backup existing name overwrite start 200" 200
if wait_contains /api/backup/status '"state":"done"' 100; then ok "backup overwrite reaches done"; else bad "backup overwrite reaches done"; fi
if wait_lock_idle; then ok "backup overwrite released lock"; else bad "backup overwrite released lock"; fi

api DELETE /api/backups/boot-test.img -
expect_code "DELETE backup 200" 200
if [ ! -e "$ROOT/cache/backups/boot-test.img" ]; then ok "backup file removed"; else bad "backup file removed"; fi
api DELETE /api/backups/boot-test.img -
expect_code "DELETE missing backup 404" 404

# ===========================================================================
# 9) backups: stream mode (5 MiB system partition) + offer/status + abort
# ===========================================================================
SYS_MD5=$(md5_of "$ROOT/dev/sysdev")
SYS_SIZE=$(wc -c <"$ROOT/dev/sysdev" | tr -d ' ')

api POST /api/backups '{"partition":"system","dest":"stream"}'
expect_code "backup system stream start 200" 200
body_has "stream offer state" '"state":"offer"'
body_has "stream offer download_url" '"download_url":"/api/backups/stream?token='
body_has "stream offer expires_in" '"expires_in":300'
body_has "stream offer total" "\"total\":$SYS_SIZE"
body_has "stream offer owner web" '"owner":"web"'
DL_URL=$(sed -n 's/.*"download_url":"\([^"]*\)".*/\1/p' "$BODY" | head -n1)
TOKEN=$(printf '%s' "$DL_URL" | sed -n 's/.*token=//p')
if [ -n "$TOKEN" ] && [ "${#TOKEN}" -ge 32 ]; then ok "stream offer token present"; else bad "stream offer token present" "url=$DL_URL"; fi

api GET /api/backup/status -
expect_code "GET /api/backup/status offer 200" 200
body_has "backup status state offer" '"state":"offer"'
body_has "backup status offer_token" "\"offer_token\":\"$TOKEN\""
body_has "backup status download_url" "\"download_url\":\"$DL_URL\""

api GET "/api/backups/stream?token=deadbeefdeadbeef" -
expect_code "stream bad token 409" 409
body_has "stream bad token error" '"error":"bad-token"'

LAST_CODE=$(curl -sS -m 30 -b "$COOKIE" -D "$HDR" -o "$WORK/stream1.bin" \
    -w '%{http_code}' "$BASE$DL_URL" 2>/dev/null) || LAST_CODE="000"
expect_code "GET stream download 200" 200
hdr_has "stream Content-Type octet-stream" "Content-Type: application/octet-stream"
hdr_has "stream Content-Disposition filename" "Content-Disposition: attachment; filename=\"system-"
hdr_has "stream X-Netrec-Partition" "X-Netrec-Partition: system"
hdr_has "stream Content-Length" "Content-Length: $SYS_SIZE"
if cmp -s "$WORK/stream1.bin" "$ROOT/dev/sysdev"; then ok "stream downloaded 5MiB content matches system dev"; else bad "stream downloaded 5MiB content matches system dev"; fi
if wait_contains /api/backup/status '"state":"done"' 100; then ok "stream reaches done"; else bad "stream reaches done"; fi
api GET /api/backup/status -
body_has "stream done md5" "\"md5\":\"$SYS_MD5\""
if wait_lock_idle; then ok "stream done released lock"; else bad "stream done released lock"; fi
api GET "$DL_URL" -
expect_code "stream token single-use (reuse 409)" 409
body_has "stream reuse bad-token" '"error":"bad-token"'

# stream cancel while offer active
api POST /api/backups '{"partition":"system","dest":"stream"}'
expect_code "second stream offer starts 200" 200
DL2=$(sed -n 's/.*"download_url":"\([^"]*\)".*/\1/p' "$BODY" | head -n1)
api POST /api/backups/stream-cancel -
expect_code "POST /api/backups/stream-cancel 200" 200
body_has "stream cancel state cancelled" '"state":"cancelled"'
if wait_lock_idle; then ok "stream cancel released lock"; else bad "stream cancel released lock"; fi
api GET "$DL2" -
expect_code "cancelled stream token rejected" 409

# /api/backup/cancel when idle -> 409 not-busy
api POST /api/backup/cancel -
expect_code "backup cancel idle 409" 409
body_has "backup cancel idle error" '"error":"not-busy"'

# device-side offer (owner=gui) received via /api/backup/status + stream + concurrency/abort
ctl_env_run() {
    ( export NETREC_ROOT="$ROOT" NETREC_RUN="$RUN" NETREC_CONF="$CONF"
      export NETREC_DEVS_FILE="$ROOT/no-devs" NETREC_SYS_BLOCK="$ROOT/no-sys"
      export NETREC_MISC_FALLBACK="/nonexistent/misc"
      export NETREC_CACHE_FREE_OVERRIDE=1073741824
      export NETREC_WIFI_LIB="$WIFI_LIB"
      export FAKE_DMESG_FILE="$DMESG_FILE"
      export NETREC_TEST_REBOOT_LOG="$REBOOT_LOG"
      export PATH="$FAKEBIN:/usr/bin:/bin"
      exec sh "$CTL" "$@" )
}
OUT=$(ctl_env_run backup-start system dest=stream owner=gui 2>&1)
case "$OUT" in *"state=offer"*) ok "ctl device offer creates stream offer" ;; *) bad "ctl device offer creates stream offer" "$OUT" ;; esac
api GET /api/backup/status -
expect_code "GET /api/backup/status device offer 200" 200
body_has "device offer state offer" '"state":"offer"'
body_has "device offer owner gui" '"owner":"gui"'
body_has "device offer exposes offer_token" '"offer_token":'
body_has "device offer exposes download_url" '"download_url":"/api/backups/stream?token='
DL3=$(sed -n 's/.*"download_url":"\([^"]*\)".*/\1/p' "$BODY" | head -n1)

# concurrency: slow stream in background, /api/status still responds quickly
curl -sS -m 1 --limit-rate 32k -b "$COOKIE" -o /dev/null "$BASE$DL3" >/dev/null 2>&1 &
_bg=$!
sleep 0.3
_t0=$(date +%s)
api GET /api/status -
expect_code "GET /api/status responds during active stream" 200
_t1=$(date +%s)
if [ $((_t1 - _t0)) -le 3 ]; then ok "status during stream is timely"; else bad "status during stream is timely" "took $((_t1 - _t0))s"; fi
wait "$_bg" 2>/dev/null
if wait_lock_idle; then ok "aborted stream released lock"; else bad "aborted stream released lock"; fi
api GET /api/backup/status -
body_has "aborted stream state cancelled" '"state":"cancelled"'
body_has "aborted stream error client-abort" '"error":"client-abort"'

# ===========================================================================
# 10) restore
# ===========================================================================
cp "$ROOT/cache/images/existing.img" "$ROOT/cache/backups/rec-ok.img"
REC_MD5=$(md5_of "$ROOT/cache/backups/rec-ok.img")
api POST /api/backups/rec-ok.img/restore '{"partition":"recovery"}'
expect_code "restore recovery missing confirm 400" 400
body_has "restore confirm-required" '"error":"confirm-required"'
api POST /api/backups/rec-ok.img/restore '{"partition":"recovery","confirm":true}'
expect_code "restore recovery start 200" 200
body_has "restore start ok" '"ok":true'
body_has "restore start partition" '"partition":"recovery"'
body_has "restore start owner web" '"owner":"web"'
if wait_contains /api/restore/status '"state":"done"' 120; then ok "restore recovery reaches done"; else bad "restore recovery reaches done"; fi
api GET /api/restore/status -
body_has "restore done verify_md5" "\"verify_md5\":\"$REC_MD5\""
body_has "restore done message" '恢复完成（已回读校验）'
if wait_lock_idle; then ok "restore released lock"; else bad "restore released lock"; fi
resize_recdev

cp "$ROOT/cache/images/existing.img" "$ROOT/cache/backups/sys-bk.img"
api POST /api/backups/sys-bk.img/restore '{"partition":"system","confirm":true}'
expect_code "restore system missing danger_ack 400" 400
body_has "restore system danger-ack-required" '"error":"danger-ack-required"'
api POST /api/backups/sys-bk.img/restore '{"partition":"system","confirm":true,"danger_ack":true}'
expect_code "restore system with danger_ack 200" 200
if wait_contains /api/restore/status '"state":"done"' 120; then ok "restore system reaches done"; else bad "restore system reaches done"; fi
if wait_lock_idle; then ok "restore system released lock"; else bad "restore system released lock"; fi

# restore cancel while running (slow dd wrapper)
cp "$ROOT/cache/images/big.img" "$ROOT/cache/backups/rec-big.img"
: >"$SLOW_FLAG"
api POST /api/backups/rec-big.img/restore '{"partition":"recovery","confirm":true}'
expect_code "restore big start 200" 200
api POST /api/restore/cancel -
expect_code "restore cancel active web job 200" 200
body_has "restore cancel state cancelled" '"state":"cancelled"'
body_has "restore cancel message" '已取消'
rm -f "$SLOW_FLAG"
if wait_lock_idle; then ok "restore cancel released lock"; else bad "restore cancel released lock"; fi
api POST /api/restore/cancel -
expect_code "restore cancel idle 409" 409

# ===========================================================================
# 11) logs / dmesg
# ===========================================================================
api GET /api/logs/sources -
expect_code "GET /api/logs/sources 200" 200
body_has "log sources netrec" '"id":"netrec"'
body_has "log sources gui" '"id":"gui"'
body_has "log sources ctl" '"id":"ctl"'
body_has "log sources web" '"id":"web"'

api GET "/api/logs?source=netrec&lines=50" -
expect_code "GET /api/logs netrec 200" 200
body_has "log content source" '"source":"netrec"'
body_has "log redacted marker" '<redacted>'
body_not "log hides token value" 'supersecret123'
body_not "log hides password value" 'hunter2'

api GET "/api/logs?source=../../etc/passwd" -
expect_code "logs bad source 400" 400
body_has "logs bad source error" '"error":"bad-source"'
api GET "/api/logs?source=netrec&lines=999999" -
expect_code "logs bad lines 400" 400

code=$(curl -sS -m 10 -b "$COOKIE" -H 'Accept: text/plain' -o "$BODY" -w '%{http_code}' \
    "$BASE/api/logs?source=netrec&lines=50")
eq "$code" "200" "GET /api/logs text/plain 200"
body_has "logs text/plain redacted" '<redacted>'
body_not "logs text/plain no JSON" '"source":"netrec"'

curl_code -b "$COOKIE" "$BASE/api/logs/download?source=netrec"
expect_code "GET /api/logs/download 200" 200
hdr_has "logs download filename" 'Content-Disposition: attachment; filename="netrec.log"'
body_has "logs download redacted" '<redacted>'
body_not "logs download hides secret" 'supersecret123'
curl_code -b "$COOKIE" "$BASE/api/logs/download?source=all"
expect_code "GET /api/logs/download?source=all 200" 200
hdr_has "logs download all filename" 'filename="netrec-logs.txt"'

api GET /api/dmesg -
expect_code "GET /api/dmesg 200" 200
body_has "dmesg source" '"source":"dmesg"'
body_has "dmesg redacts mac" '<mac>'
body_has "dmesg redacts cred" '<redacted>'
body_not "dmesg hides raw mac" 'aa:bb:cc:dd:ee:ff'
body_not "dmesg hides raw token" 'abc123'

# ===========================================================================
# 12) reboot
# ===========================================================================
rm -f "$REBOOT_LOG"
api POST /api/reboot '{"confirm":false,"target":"system"}'
expect_code "reboot missing confirm 400" 400
body_has "reboot confirm-required" '"error":"confirm-required"'
if [ ! -f "$REBOOT_LOG" ]; then ok "reboot not run without confirm"; else bad "reboot not run without confirm"; fi
api POST /api/reboot '{"confirm":true,"target":"boot"}'
expect_code "reboot bad target 400" 400
api POST /api/reboot '{"confirm":true,"target":"system"}'
expect_code "reboot system 200" 200
body_has "reboot response" '"reboot":true'
body_has "reboot response target" '"target":"system"'
if grep -q -- '-f' "$REBOOT_LOG" 2>/dev/null; then ok "fake reboot invoked"; else bad "fake reboot invoked"; fi
api POST /api/reboot '{"confirm":true,"target":"recovery"}'
expect_code "reboot recovery 200" 200
if grep -q -- 'boot-recovery' "$ROOT/dev/miscdev" 2>/dev/null; then ok "reboot recovery wrote BCB"; else bad "reboot recovery wrote BCB"; fi

# ===========================================================================
# 13) log hygiene + graceful shutdown
# ===========================================================================
if [ -f "$LOGFILE" ]; then
    if grep -q '314159' "$LOGFILE" 2>/dev/null; then bad "web log does not contain PIN"; else ok "web log does not contain PIN"; fi
    if grep -q "$SID" "$LOGFILE" 2>/dev/null; then bad "web log does not contain session cookie"; else ok "web log does not contain session cookie"; fi
    if grep -q 'secret123' "$LOGFILE" 2>/dev/null; then bad "web log does not contain Wi-Fi PSK"; else ok "web log does not contain Wi-Fi PSK"; fi
    if grep -q "$TOKEN" "$LOGFILE" 2>/dev/null; then bad "web log does not contain stream token"; else ok "web log does not contain stream token"; fi
else
    bad "web log file created"
fi

kill -TERM "$SRV_PID" 2>/dev/null
_wait=0
while kill -0 "$SRV_PID" 2>/dev/null && [ "$_wait" -lt 60 ]; do
    sleep 0.05
    _wait=$((_wait + 1))
done
if kill -0 "$SRV_PID" 2>/dev/null; then
    bad "server exits gracefully on SIGTERM"
    kill -9 "$SRV_PID" 2>/dev/null
else
    wait "$SRV_PID" 2>/dev/null
    _rc=$?
    if [ "$_rc" = "0" ] || [ "$_rc" = "143" ]; then ok "server exits gracefully on SIGTERM"; else bad "server exits gracefully on SIGTERM" "rc=$_rc"; fi
fi
SRV_PID=""

printf '\nnetrec-web tests: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
