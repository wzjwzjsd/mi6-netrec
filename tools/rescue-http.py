#!/usr/bin/env python3
# netrec rescue HTTP server:
#  - GET /fix.sh        -> serve $HOME/mi6-netrec/artifacts/rescue/fix.sh
#  - POST /upload/<name> -> save body to artifacts/rescue/upload/<name>
#  - GET /file/<path>   -> serve files from artifacts/rescue/ (e.g. backup images)
# listens on 0.0.0.0:8000
import http.server, socketserver, os, urllib.parse, sys

BASE = os.path.expanduser(os.environ.get("NETREC_RESCUE_DIR", "~/mi6-netrec/artifacts/rescue"))
UPLOAD = os.path.join(BASE, "upload")
os.makedirs(UPLOAD, exist_ok=True)

class H(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **kw):
        super().__init__(*a, directory=BASE, **kw)

    def log_message(self, fmt, *args):
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))
        sys.stderr.flush()

    def _send_file(self, path, ctype="application/octet-stream"):
        if not os.path.isfile(path):
            self.send_error(404); return
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(open(path,'rb').read())))
        self.end_headers()
        with open(path, "rb") as f:
            self.wfile.write(f.read())

    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        if u.path == "/fix.sh":
            self._send_file(os.path.join(BASE, "fix.sh"), "text/plain; charset=utf-8")
        elif u.path.startswith("/file/"):
            rel = urllib.parse.unquote(u.path[len("/file/"):])
            self._send_file(os.path.join(BASE, rel))
        else:
            super().do_GET()

    def do_POST(self):
        u = urllib.parse.urlparse(self.path)
        if u.path.startswith("/upload/"):
            name = os.path.basename(urllib.parse.unquote(u.path[len("/upload/"):])) or "upload.bin"
            n = int(self.headers.get("Content-Length", 0))
            data = self.rfile.read(n)
            open(os.path.join(UPLOAD, name), "wb").write(data)
            sys.stderr.write("uploaded %s (%d bytes)\n" % (name, n)); sys.stderr.flush()
            self.send_response(200); self.end_headers(); self.wfile.write(b"OK\n")
        else:
            self.send_error(404)

if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8000
    socketserver.ThreadingTCPServer.allow_reuse_address = True
    with socketserver.ThreadingTCPServer(("0.0.0.0", port), H) as httpd:
        sys.stderr.write("serving %s on 0.0.0.0:%d\n" % (BASE, port)); sys.stderr.flush()
        httpd.serve_forever()
