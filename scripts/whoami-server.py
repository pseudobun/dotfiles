"""Answer http://127.0.0.1:47999/ with this Mac's LocalHostName.

Lets an agent driving a browser tell which Mac that browser runs on:
open the URL in the browser and read the page title (whoami: <host>).
"""
import http.server
import subprocess


def host():
    return subprocess.run(
        ["/usr/sbin/scutil", "--get", "LocalHostName"],
        capture_output=True, text=True,
    ).stdout.strip() or "unknown"


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        h = host()
        body = f"<!doctype html><title>whoami: {h}</title><h1>{h}</h1>\n".encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


http.server.HTTPServer(("127.0.0.1", 47999), Handler).serve_forever()
