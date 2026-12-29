"""Files for RunnerTests to download: /<megabytes>/<seconds>/<name>.

Sends that many megabytes over that many seconds, honours Range, and answers
404 to anything else. Run it before the tests, from the repository root:

    python3 ios/RunnerTests/server.py 8099 &
    flutter build ios --simulator --debug --config-only
    cd ios && xcodebuild test -workspace Runner.xcworkspace -scheme Runner \\
      -destination 'platform=iOS Simulator,name=iPhone 16 Pro' \\
      CODE_SIGN_IDENTITY=-

The build has to be signed, if only to run locally: iOS refuses background
transfers to an unsigned app.
"""
import re
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CHUNK = 64 * 1024


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        m = re.fullmatch(r"/(\d+)/(\d+)/[\w.]+", self.path)
        if not m:
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        size, seconds = int(m[1]) * 1024 * 1024, int(m[2])
        asked = re.match(r"bytes=(\d+)-", self.headers.get("Range", ""))
        start = int(asked[1]) if asked else 0
        self.send_response(206 if asked else 200)
        self.send_header("Content-Length", str(size - start))
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("ETag", '"fixed"')
        if asked:
            self.send_header("Content-Range", f"bytes {start}-{size - 1}/{size}")
        self.end_headers()
        began = time.monotonic()
        try:
            for at in range(start, size, CHUNK):
                self.wfile.write(b"x" * min(CHUNK, size - at))
                due = began + seconds * (at + CHUNK - start) / size
                time.sleep(max(0, due - time.monotonic()))
        except OSError:
            pass


ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
