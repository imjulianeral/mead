#!/usr/bin/env python3
"""A stand-in for OLS that records what it receives and answers from a script.

Scripts and records are base64, so that mead does not translate them.
Requests named test/echo return params.reply after replacing @VIEW@ with the
workspace directory. test/seen returns every message so far. test/flood sends a
large message while the client is still sending.
"""
import base64
import json
import sys

view = ""
seen = []


def send(message):
    body = json.dumps({"jsonrpc": "2.0", **message}).encode()
    sys.stdout.buffer.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
    sys.stdout.buffer.flush()


while True:
    length = 0
    while (line := sys.stdin.buffer.readline()) not in (b"\r\n", b""):
        if line.lower().startswith(b"content-length"):
            length = int(line.split(b":")[1])
    if not line:
        sys.exit(3)
    message = json.loads(sys.stdin.buffer.read(length))
    seen.append(message)
    method, params = message.get("method"), message.get("params")
    if method == "initialize":
        view = params["rootUri"]
        result = {"capabilities": {"textDocumentSync": {"openClose": True, "change": 2}}}
    elif method == "test/seen":
        result = {"seen": base64.b64encode(json.dumps(seen).encode()).decode()}
    elif method in ("test/echo", "textDocument/formatting", "textDocument/semanticTokens/full"):
        result = json.loads(base64.b64decode(params["reply"]).decode().replace("@VIEW@", view))
    elif method == "test/flood":
        result = {"text": "x" * 4_000_000}
    elif method == "exit":
        sys.exit(7)
    else:
        result = None
    if "id" in message and method:
        send({"id": message["id"], "result": result})
