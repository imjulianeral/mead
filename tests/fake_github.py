#!/usr/bin/env python3
"""Serves the parts of the GitHub REST API that mead uses.

Usage: fake_github.py <directory>

<directory>/releases.json maps "owner/repo" to a list of releases in API layout.
Asset bytes come from <directory>/assets/<id>. Every request is appended to
<directory>/requests.log. The chosen port is written to <directory>/port.
"""
import json
import os
import re
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = sys.argv[1]
PER_PAGE = 2


class Handler(BaseHTTPRequestHandler):
    def reply(self, status, body, headers=()):
        self.send_response(status)
        for name, value in headers:
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        with open(os.path.join(ROOT, "requests.log"), "a") as log:
            log.write(self.path + "\n")
        with open(os.path.join(ROOT, "releases.json")) as f:
            repos = json.load(f)
        path, _, query = self.path.partition("?")
        if m := re.fullmatch(r"/repos/([^/]+/[^/]+)/releases/assets/(\d+)", path):
            ids = {str(a["id"]) for r in repos.get(m[1], []) for a in r["assets"]}
            if m[2] in ids and "octet-stream" in self.headers.get("Accept", ""):
                # GitHub redirects downloads to its storage host.
                return self.reply(302, b"", [("Location", f"/storage/{m[2]}")])
        elif m := re.fullmatch(r"/storage/(\d+)", path):
            with open(os.path.join(ROOT, "assets", m[1]), "rb") as f:
                return self.reply(200, f.read())
        elif m := re.fullmatch(r"/repos/([^/]+/[^/]+)/releases/tags/(.+)", path):
            for r in repos.get(m[1], []):
                if r["tag_name"] == m[2]:
                    return self.reply(200, json.dumps(r).encode())
        elif m := re.fullmatch(r"/repos/([^/]+/[^/]+)/releases", path):
            if m[1] in repos:
                page = int(dict(p.split("=") for p in query.split("&") if "=" in p).get("page", 1))
                items = repos[m[1]]
                headers = []
                if len(items) > page * PER_PAGE:
                    host = self.headers["Host"]
                    headers.append(("Link", f'<http://{host}{path}?page={page + 1}>; rel="next"'))
                return self.reply(200, json.dumps(items[(page - 1) * PER_PAGE : page * PER_PAGE]).encode(), headers)
        self.reply(404, b"{}")

    def log_message(self, *args):
        pass


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(os.path.join(ROOT, "port.tmp"), "w") as f:
    f.write(str(server.server_port))
os.rename(os.path.join(ROOT, "port.tmp"), os.path.join(ROOT, "port"))
server.serve_forever()
