"""What control.py and restart.py share: a small web server, the browser in a
session as somebody at the keyboard sees it, and checks."""
import http.server
import os
import sys
import threading
import time

from fakeproxy import KEYPRESS, SHMIMAGE, Proxy
from keys import CTRL, KEYS, SHIFT, type_text

served = []
failed = 0


class Web(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        host = self.headers["Host"]
        served.append(host + self.path)
        body = f"<!doctype html><title>Page {host}{self.path}</title><body style='margin:0;background:#123456'><script>document.title += ' with script'</script>".encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


def web(port):
    server = http.server.ThreadingHTTPServer(("127.0.0.1", int(port)), Web)
    threading.Thread(target=server.serve_forever, daemon=True).start()


def check(name, ok, note=""):
    global failed
    failed += not ok
    print(f"{'ok  ' if ok else 'FAIL'} {name}{f': {note}' if note != '' else ''}", flush=True)


def finish():
    print(f"{failed} failed")
    sys.exit(bool(failed))


class Browser(Proxy):
    """A session that has been handed out. `log` is the daemon's."""

    def __init__(self, sock, grants, log, domid=None):
        self.daemon_log = log
        end = time.monotonic() + 60
        while "ready after" not in self.daemon() and time.monotonic() < end:
            if "ended while starting" in self.daemon():
                sys.exit("no session starts")
            time.sleep(0.1)
        super().__init__(sock, grants, domid or os.getpid())

    def daemon(self):
        return open(self.daemon_log, errors="replace").read()

    def show(self, safer=False):
        self.activate("us++", safer)
        self.wait(SHMIMAGE, 30)

    def until(self, f, timeout=20):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            if f():
                return True
            self.recv(0.1)
        return False

    def go(self, url):
        self.words(KEYPRESS, 2, 0, 0, 0, CTRL)
        self.key(KEYS["l"])
        self.words(KEYPRESS, 3, 0, 0, 0, CTRL)
        self.settle(0.3)
        type_text(self, f"http://{url}\n")

    def visit(self, url, title):
        """an http page; the first time the browser wants to be told that this is meant"""
        self.go(url)
        if self.until(lambda: title in self.title or "Not Available" in self.title) and title not in self.title:
            self.settle()
            self.click(873, 719)       # "Continue to HTTP Site"
            self.until(lambda: title in self.title)
        return title in self.title

    def new_identity(self, png):
        """asks for one with the keys and says yes"""
        self.words(KEYPRESS, 2, 0, 0, 0, SHIFT)
        self.chord(CTRL, KEYS["u"])
        self.words(KEYPRESS, 3, 0, 0, 0, SHIFT)
        self.settle()
        self.png(png)
        self.key(KEYS["\n"])

    def circuit(self, png):
        """opens and closes the circuit display, a panel under the first
        button of the address bar; how many rows of the window it changed"""
        self.settle()
        before = self.pixels()
        self.click(135, 64)
        self.settle()
        after = self.pixels()
        self.png(png)
        self.key(9)
        self.settle(0.5)
        return sum(a != b for a, b in zip(before, after))
