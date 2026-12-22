#!/usr/bin/env python3
"""Editor integration tests for `mead lsp`.

Usage: editor.py <mead> <project>

The project has src/main.odin, which imports the dependency "lib". Cases with the
real server run when MEAD_TEST_OLS names an ols executable or `ols` is on PATH.
"""
import base64
import json
import os
import queue
import shutil
import subprocess
import sys
import threading
import time

MEAD, ROOT = os.path.abspath(sys.argv[1]), os.path.realpath(sys.argv[2])
HERE = os.path.dirname(os.path.abspath(__file__))
URI = "file://" + ROOT
MAIN = URI + "/src/main.odin"
passed = failed = 0


def check(name, ok, detail=""):
    global passed, failed
    if ok:
        passed += 1
        print("ok  ", name)
    else:
        failed += 1
        print("FAIL", name, "\n    ", str(detail)[:1500])


class Client:
    def __init__(self, ols, cwd=ROOT, uri=URI):
        env = {**os.environ, "MEAD_OLS": ols}
        self.process = subprocess.Popen([MEAD, "lsp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, cwd=cwd, env=env)
        self.inbox, self.notes, self.last_id = queue.Queue(), [], 0
        threading.Thread(target=self.read, daemon=True).start()
        self.initialized = self.request("initialize", {"processId": None, "rootUri": uri, "capabilities": {}, "workspaceFolders": [{"uri": uri, "name": "p"}]})
        self.notify("initialized", {})

    def read(self):
        out = self.process.stdout
        while True:
            length = 0
            while (line := out.readline()) not in (b"\r\n", b""):
                if line.lower().startswith(b"content-length"):
                    length = int(line.split(b":")[1])
            if not line:
                return self.inbox.put(None)
            self.inbox.put(json.loads(out.read(length)))

    def write(self, message):
        body = json.dumps({"jsonrpc": "2.0", **message}).encode()
        self.process.stdin.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
        self.process.stdin.flush()

    def notify(self, method, params):
        self.write({"method": method, "params": params})

    def request(self, method, params):
        if params and "reply" in params:
            params = {**params, "reply": base64.b64encode(json.dumps(params["reply"]).encode()).decode()}
        self.last_id += 1
        self.write({"id": self.last_id, "method": method, "params": params})
        return self.wait(self.last_id)

    def wait(self, wanted):
        while True:
            message = self.inbox.get(timeout=20)
            if message is None:
                raise RuntimeError("mead lsp closed its output")
            if message.get("id") == wanted and "method" not in message:
                return message.get("result")
            self.notes.append(message)

    def wait_note(self, matches, seconds=10):
        end = time.time() + seconds
        while time.time() < end:
            for note in self.notes:
                if matches(note):
                    return note
            try:
                self.notes.append(self.inbox.get(timeout=0.2))
            except queue.Empty:
                pass
        return None

    def open(self, text, uri=MAIN):
        self.notify("textDocument/didOpen", {"textDocument": {"uri": uri, "languageId": "odin", "version": 1, "text": text}})

    def seen(self):
        return json.loads(base64.b64decode(self.request("test/seen", {})["seen"]))

    def close(self):
        self.request("shutdown", None)
        self.notify("exit", None)
        return self.process.wait(10)


def span(line, start, end):
    return {"start": {"line": line, "character": start}, "end": {"line": line, "character": end}}


with open(ROOT + "/src/main.odin") as f:
    SOURCE = f.read()
LINE = SOURCE.split("\n").index('import "lib"')
GENERATED = 'import lib "../deps/lib/src"'
GROWTH = len(GENERATED) - len('import "lib"')
VIEW = URI + "/.mead/editor/project"


def fake_server():
    c = Client(os.path.join(HERE, "fake_ols.py"))
    check("the editor is asked for full text", c.initialized["capabilities"]["textDocumentSync"]["change"] == 1, c.initialized)
    c.open(SOURCE)
    seen = c.seen()
    check("the server works in the generated copy", seen[0]["params"]["rootUri"] == VIEW, seen[0])
    opened = next(m for m in seen if m["method"] == "textDocument/didOpen")["params"]["textDocument"]
    check("opened text is rewritten", GENERATED in opened["text"] and opened["uri"] == VIEW + "/src/main.odin", opened)

    unsaved = SOURCE.replace("main ::", "// é𝄞\n\nmain ::")
    c.notify("textDocument/didChange", {"textDocument": {"uri": MAIN, "version": 2}, "contentChanges": [{"text": unsaved}]})
    change = c.seen()[-2]
    check("unsaved text is rewritten", change["params"]["contentChanges"][0]["text"] == unsaved.replace('import "lib"', GENERATED), change)
    with open(ROOT + "/src/main.odin") as f:
        check("the project's own file is untouched", f.read() == SOURCE)

    doc = {"textDocument": {"uri": MAIN}}
    c.request("test/echo", {**doc, "position": {"line": LINE, "character": 12}, "reply": None})
    check("positions after an import move right", c.seen()[-2]["params"]["position"]["character"] == 12 + GROWTH)
    c.request("test/echo", {**doc, "position": {"line": LINE + 3, "character": 12}, "reply": None})
    check("other lines keep their positions", c.seen()[-2]["params"]["position"]["character"] == 12)

    r = c.request("test/echo", {**doc, "reply": {"uri": "@VIEW@/src/main.odin", "range": span(LINE, 7, len(GENERATED))}})
    check("results point to the original file", r == {"uri": MAIN, "range": span(LINE, 7, 12)}, r)
    r = c.request("test/echo", {**doc, "reply": {"uri": "@VIEW@/deps/lib/src/lib.odin", "range": span(2, 0, 5)}})
    check("results in dependencies point to the installation", r == {"uri": URI + "/deps/lib/src/lib.odin", "range": span(2, 0, 5)}, r)
    r = c.request("test/echo", {**doc, "reply": [{"originSelectionRange": span(LINE, 11, len(GENERATED)), "targetUri": "@VIEW@/deps/lib/src/lib.odin", "targetRange": span(0, 0, 3), "targetSelectionRange": span(0, 0, 3)}]})
    check("links map each side by its own file", r[0]["originSelectionRange"] == span(LINE, 7, 12) and r[0]["targetRange"] == span(0, 0, 3), r)
    r = c.request("test/echo", {**doc, "reply": {"changes": {"@VIEW@/src/main.odin": [{"range": span(LINE, 0, len(GENERATED)), "newText": GENERATED}]}}})
    check("edits restore the declared name", r == {"changes": {MAIN: [{"range": span(LINE, 0, 12), "newText": 'import "lib"'}]}}, r)
    r = c.request("test/echo", {**doc, "reply": {"message": "in " + ROOT + "/.mead/editor/project/src/main.odin"}})
    check("messages name original paths", r["message"] == "in " + ROOT + "/src/main.odin", r)
    r = c.request("textDocument/semanticTokens/full", {**doc, "reply": {"data": [LINE, 0, 6, 1, 0, 0, 7, 3, 2, 0, 1, 2, 4, 3, 0]}})
    check("semantic tokens are mapped", r["data"][:3] == [LINE, 0, 6] and r["data"][5:7] == [0, 7] and r["data"][10:] == [1, 2, 4, 3, 0], r)
    c.request("textDocument/formatting", {**doc, "reply": []})
    texts = [m["params"]["contentChanges"][0]["text"] for m in c.seen() if m["method"] == "textDocument/didChange"]
    check("formatting sees the original text", texts[-2] == unsaved and GENERATED in texts[-1], texts[-2:])

    # Both pipes fill up at once.
    c.last_id += 1
    flood = c.last_id
    c.write({"id": flood, "method": "test/flood", "params": {}})
    big = SOURCE + "// " + "y" * 4_000_000 + "\n"
    c.notify("textDocument/didChange", {"textDocument": {"uri": MAIN, "version": 3}, "contentChanges": [{"text": big}]})
    check("large messages cross without a deadlock", len(c.wait(flood)["text"]) == 4_000_000)

    # Saved files and the dependency graph
    helper = ROOT + "/src/helper.odin"
    with open(helper, "w") as f:
        f.write('package main\n\nimport "lib"\n\nhelper :: lib.VALUE\n')
    c.notify("workspace/didChangeWatchedFiles", {"changes": []})
    c.seen()
    copy = ROOT + "/.mead/editor/project/src/helper.odin"
    check("new files reach the copy rewritten", os.path.exists(copy) and GENERATED in open(copy).read())
    os.remove(helper)
    c.notify("textDocument/didSave", {**doc, "text": SOURCE})
    c.seen()
    check("deleted files leave the copy", not os.path.exists(copy))
    manifest = open(ROOT + "/meade.kdl").read()
    with open(ROOT + "/meade.kdl", "w") as f:
        f.write("schema 1\nbroken {\n")
    c.notify("textDocument/didSave", {**doc, "text": SOURCE})
    note = c.wait_note(lambda n: n.get("method") == "window/showMessage")
    check("an invalid manifest is reported, not fatal", note and "meade.kdl" in note["params"]["message"], note)
    with open(ROOT + "/meade.kdl", "w") as f:
        f.write(manifest)
    c.notify("textDocument/didSave", {**doc, "text": SOURCE})
    change = [m for m in c.seen() if m["method"] == "textDocument/didChange"][-1]
    check("open documents recover with the manifest", GENERATED in change["params"]["contentChanges"][0]["text"], change)
    check("the server's exit code is returned", c.close() == 7)

    # Linked directories lead to files that mead does not own.
    shared = os.path.dirname(ROOT) + "/shared"
    os.mkdir(shared)
    with open(shared + "/shared.odin", "w") as f:
        f.write('package shared\n\nimport "lib"\n')
    os.chmod(shared + "/shared.odin", 0o600)
    os.symlink(shared, ROOT + "/shared")
    c = Client(os.path.join(HERE, "fake_ols.py"))
    with open(shared + "/shared.odin", "a") as f:
        f.write("// edited\n")
    c.notify("workspace/didChangeWatchedFiles", {"changes": []})
    c.seen()
    with open(shared + "/shared.odin") as f:
        text = f.read()
    check("files behind a linked directory are untouched", text == 'package shared\n\nimport "lib"\n// edited\n' and os.stat(shared + "/shared.odin").st_mode & 0o777 == 0o600, text)
    c.close()
    os.remove(ROOT + "/shared")

    elsewhere = os.path.dirname(ROOT) + "/elsewhere"
    os.makedirs(elsewhere + "/editor")
    open(elsewhere + "/editor/keep", "w").close()
    os.rename(ROOT + "/.mead", ROOT + "/mead.aside")
    os.symlink(elsewhere, ROOT + "/.mead")
    c = Client(os.path.join(HERE, "fake_ols.py"))
    note = c.wait_note(lambda n: n.get("method") == "window/showMessage")
    check("a linked .mead is reported", note and "is a symbolic link" in note["params"]["message"], note)
    with open(ROOT + "/src/main.odin", "a") as f:
        f.write("\n")
    c.notify("workspace/didChangeWatchedFiles", {"changes": []})
    c.seen()
    listed = [os.path.join(d, n) for d, dirs, files in os.walk(elsewhere) for n in dirs + files]
    check("the target of a linked .mead is unchanged", sorted(listed) == [elsewhere + "/editor", elsewhere + "/editor/keep"], listed)
    c.close()
    os.remove(ROOT + "/.mead")
    os.rename(ROOT + "/mead.aside", ROOT + "/.mead")
    with open(ROOT + "/src/main.odin", "w") as f:
        f.write(SOURCE)

    outside = os.path.dirname(ROOT)
    c = Client(os.path.join(HERE, "fake_ols.py"), cwd=outside, uri="file://" + outside)
    c.open(SOURCE, "file://" + outside + "/x.odin")
    seen = c.seen()
    check("other folders pass through unchanged", seen[0]["params"]["rootUri"] == "file://" + outside and seen[2]["params"]["textDocument"]["text"] == SOURCE, seen)
    c.close()


def real_server(ols):
    c = Client(ols)
    c.open(SOURCE)
    doc = {"textDocument": {"uri": MAIN}}
    lines = SOURCE.split("\n")
    use = next(i for i, l in enumerate(lines) if "lib.VALUE" in l)
    at = {"line": use, "character": lines[use].index("VALUE") + 1}
    r = c.request("textDocument/definition", {**doc, "position": at})
    check("OLS: definition opens the installed dependency", URI + "/deps/lib/src/lib.odin" in json.dumps(r), r)
    r = c.request("textDocument/hover", {**doc, "position": at})
    check("OLS: hover resolves a dependency", "VALUE" in json.dumps(r), r)
    dot = {"line": use, "character": lines[use].index("lib.") + 4}
    r = c.request("textDocument/completion", {**doc, "position": dot, "context": {"triggerKind": 2, "triggerCharacter": "."}})
    check("OLS: completion lists a dependency's names", "VALUE" in json.dumps(r), r)
    r = c.request("textDocument/formatting", {**doc, "options": {"tabSize": 4, "insertSpaces": False}})
    check("OLS: formatting never shows generated paths", r is not None and "deps/lib" not in json.dumps(r), r)
    broken = SOURCE.replace("lib.VALUE", "lib.MISSING")
    with open(ROOT + "/src/main.odin", "w") as f:
        f.write(broken)
    c.notify("textDocument/didChange", {"textDocument": {"uri": MAIN, "version": 2}, "contentChanges": [{"text": broken}]})
    c.notify("textDocument/didSave", {**doc, "text": broken})
    note = c.wait_note(lambda n: n.get("method") == "textDocument/publishDiagnostics" and "MISSING" in json.dumps(n))
    check("OLS: diagnostics appear in the original file", note and note["params"]["uri"] == MAIN, note or c.notes)
    check("OLS: names resolve, so nothing else is reported", not any("does not exist" in json.dumps(n) for n in c.notes), c.notes)
    with open(ROOT + "/src/main.odin", "w") as f:
        f.write(SOURCE)
    c.close()


fake_server()
ols = os.environ.get("MEAD_TEST_OLS") or shutil.which("ols")
if ols:
    real_server(ols)
else:
    print("skip cases with the real OLS (set MEAD_TEST_OLS)")
print(f"\n{passed} passed, {failed} failed")
sys.exit(failed > 0)
