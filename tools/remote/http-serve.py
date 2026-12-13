#!/usr/bin/env python3
# =============================================================================
# http-serve.py — put-file.sh 专用的极简 HTTP 文件服务（主机侧）
#
# 只做一件事：把 --dir 目录以 HTTP 提供，给设备侧 busybox wget 下载。
# 与 python -m http.server 的区别：
#   * --port 0 时由内核分配端口，并把真实端口用一行机器可读输出打到 stdout
#     （"NETREC_HTTP addr=... port=... dir=..."），put-file.sh 据此拼 URL；
#   * 绑定地址可控（默认 0.0.0.0），避免 IPv6-only 绑定导致手机连不上；
#   * 请求日志走 stderr，不污染 stdout。
#
# 用法： python3 http-serve.py --dir DIR [--bind 0.0.0.0] [--port 0]
# 退出： SIGTERM/SIGINT 正常退出。
# =============================================================================
import argparse
import functools
import http.server
import socketserver
import sys


class Handler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, fmt, *args):
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))
        sys.stderr.flush()


class Server(socketserver.ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = True


def main() -> int:
    ap = argparse.ArgumentParser(description="NETREC serve one directory over HTTP")
    ap.add_argument("--dir", required=True, help="directory to serve")
    ap.add_argument("--bind", default="0.0.0.0", help="bind address (default 0.0.0.0)")
    ap.add_argument("--port", type=int, default=0, help="port (0 = auto)")
    args = ap.parse_args()

    handler = functools.partial(Handler, directory=args.dir)
    with Server((args.bind, args.port), handler) as httpd:
        addr, port = httpd.socket.getsockname()[:2]
        print("NETREC_HTTP addr=%s port=%d dir=%s" % (addr, port, args.dir), flush=True)
        try:
            httpd.serve_forever(poll_interval=0.2)
        except (KeyboardInterrupt, SystemExit):
            pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
