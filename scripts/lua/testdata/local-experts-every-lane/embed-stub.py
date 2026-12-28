# @trace order:2763-q2jq
# Stub OpenAI-compatible embedding endpoint for litmus:local-experts-every-lane.
# Binds `localhost` on a free port and writes the port to argv[1]; exits on its
# own after argv[2] seconds (default 120) so an aborted fixture leaves nothing.
#   GET  /v1/models      -> lists stub-embed-2763 (the fixture index's .model)
#   POST /v1/embeddings  -> [1,0,0] when the input names "zorblax" (on topic,
#                           the fixture spec chunk's vector), else [0,0,1]
#                           (orthogonal to every fixture chunk: off topic)
# No credentials, no network beyond the loopback name.
import http.server
import json
import sys
import threading

MODEL = "stub-embed-2763"


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, obj, code=200):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.rstrip("/").endswith("/models"):
            self.reply({"object": "list", "data": [{"id": MODEL, "object": "model"}]})
        else:
            self.reply({"error": "not found"}, 404)

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n).decode("utf-8", "replace")
        if not self.path.rstrip("/").endswith("/embeddings"):
            self.reply({"error": "not found"}, 404)
            return
        try:
            text = json.dumps(json.loads(raw).get("input", ""))
        except ValueError:
            text = raw
        vec = [1.0, 0.0, 0.0] if "zorblax" in text.lower() else [0.0, 0.0, 1.0]
        self.reply({"object": "list", "model": MODEL, "data": [{"index": 0, "embedding": vec}]})


def main():
    port_file = sys.argv[1]
    life = float(sys.argv[2]) if len(sys.argv) > 2 else 120.0
    srv = http.server.HTTPServer(("localhost", 0), Handler)
    threading.Timer(life, srv.shutdown).start()
    with open(port_file + ".tmp", "w") as f:
        f.write(str(srv.server_address[1]))
    import os
    os.replace(port_file + ".tmp", port_file)
    srv.serve_forever()


if __name__ == "__main__":
    main()
