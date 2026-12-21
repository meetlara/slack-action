"""Local stand-in for the Slack webhook and the GitHub jobs API, for the tests.

POST /hook/<status>  saves the body to <dir>/payload.json and answers <status>.
GET  .../jobs, .../pulls, .../pulls/<n>  answer <dir>/jobs.json, pulls.json and pull.json (404 if missing).
Prints the port it listens on and then serves until killed.
"""
import http.server
import os
import sys

directory = sys.argv[1]


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        status = int(self.path.rsplit("/", 1)[-1] or 200)
        count_file = os.path.join(directory, "count")
        count = int(open(count_file).read()) + 1 if os.path.exists(count_file) else 1
        open(count_file, "w").write(str(count))
        open(os.path.join(directory, "payload.json"), "wb").write(body)
        self.send_response(status)
        self.end_headers()
        self.wfile.write(b"ok" if status == 200 else b"invalid_payload")

    def do_GET(self):
        last = self.path.split("?")[0].rsplit("/", 1)[-1]
        path = os.path.join(directory, "pull.json" if last.isdigit() else f"{last}.json")
        if last not in ("jobs", "pulls") and not last.isdigit() or not os.path.exists(path):
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(open(path, "rb").read())
        if os.path.exists(path + ".next"):  # what the next request gets
            os.replace(path + ".next", path)


server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
print(server.server_address[1], flush=True)
server.serve_forever()
