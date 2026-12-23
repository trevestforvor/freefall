"""Serve a single immutable test page on a private ephemeral loopback socket."""

import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

PAGE = Path(__file__).with_name("index.html").read_bytes()


class Fixture(BaseHTTPRequestHandler):
    def do_GET(self) -> None:
        if self.path != "/" or self.headers.get("Host") != f"127.0.0.1:{self.server.server_port}":
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(PAGE)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Frame-Options", "DENY")
        self.end_headers()
        self.wfile.write(PAGE)

    def log_message(self, *args) -> None:
        pass


def demo(server: ThreadingHTTPServer, url: str) -> None:
    """The manual demo never arms Freefall or connects to an existing Chrome."""
    binary = Path("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
    if not binary.is_file():
        raise SystemExit("Google Chrome is required for the web demo.")
    threading.Thread(target=server.serve_forever, daemon=True).start()
    with tempfile.TemporaryDirectory(prefix="freefall-web-") as profile:
        args = [
            str(binary),
            f"--user-data-dir={profile}",
            "--no-first-run",
            "--no-default-browser-check",
            "--disable-sync",
            "--disable-background-networking",
            "--disable-extensions",
            "--force-renderer-accessibility",
            "--window-size=1060,780",
            url,
        ]
        with subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as child:
            print(f"Choose Google Chrome ({child.pid}) in Freefall → Glimmer Goals.", flush=True)
            print("Press Control-C in this Terminal window to close the temporary browser.", flush=True)
            try:
                child.wait()
            finally:
                if child.poll() is None:
                    child.terminate()
                server.shutdown()


if __name__ == "__main__":
    with ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
        url = f"http://127.0.0.1:{server.server_port}/"
        print(url, flush=True)
        try:
            if sys.argv[1:] == ["--demo"]:
                demo(server, url)
            else:
                server.serve_forever()
        except KeyboardInterrupt:
            pass
