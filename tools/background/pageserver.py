# Serves page.html on 127.0.0.1 and writes what it reports to a log.
#   pageserver.py PORT PAGE LOG LAYOUT
import http.server, sys, time

port, page, log, layout = int(sys.argv[1]), sys.argv[2], open(sys.argv[3], "w", buffering=1), sys.argv[4]


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def answer(self, body=b"", kind="text/plain"):
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.answer(open(page, "rb").read(), "text/html")

    def do_POST(self):
        now = time.clock_gettime_ns(time.CLOCK_UPTIME_RAW)
        body = self.rfile.read(int(self.headers["Content-Length"])).decode()
        if self.path == "/layout":
            open(layout, "w").write(body)
        else:
            for line in body.split("\n"):
                log.write(f"{now} {line}\n")
        self.answer()

    def log_message(self, *a):
        pass


http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
