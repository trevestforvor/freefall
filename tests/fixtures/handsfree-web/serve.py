"""Serve just the bundled test pages on a private ephemeral loopback socket."""

import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

PAGES = {"/": Path(__file__).with_name("index.html").read_bytes()}
TEMPLATE = Path(__file__).with_name("trails.html").read_text(encoding="utf-8")


def trail(route: str, number: str, title: str, intro: str, destination: str = "", label: str = "") -> None:
    link = ""
    if destination:
        link = (
            '<div class="route"><small>Next chapter</small>'
            f'<a href="/{destination}" aria-label="{label}">{label}<span aria-hidden="true">→</span></a></div>'
        )
    content = TEMPLATE.replace("@ROUTE@", route).replace("@NUMBER@", number).replace("@TITLE@", title)
    PAGES["/" + route] = content.replace("@INTRO@", intro).replace("@NEXT@", link).encode()


trail(
    "explore",
    "01",
    "Explore the range",
    "From the valley floor to the high country. More trails below.",
    "mountains",
    "Mountain trails",
)
trail(
    "mountains", "02", "Mountain trails", "A narrow path rises above the last stand of firs.", "summit", "Summit guide"
)
trail("summit", "03", "Summit guide", "At the top, three ridges frame the valley. The trail ends here.")


class Fixture(BaseHTTPRequestHandler):
    def do_GET(self) -> None:
        if self.path not in PAGES or self.headers.get("Host") != f"127.0.0.1:{self.server.server_port}":
            self.send_error(404)
            return
        page = PAGES[self.path]
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(page)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Frame-Options", "DENY")
        self.end_headers()
        self.wfile.write(page)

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
        if sys.argv[1:] == ["--explore"]:
            url += "explore"
        print(url, flush=True)
        try:
            if sys.argv[1:] in (["--demo"], ["--explore"]):
                demo(server, url)
            else:
                server.serve_forever()
        except KeyboardInterrupt:
            pass
