#!/usr/bin/env python3
"""Minimal stdio LSP fixture for symbol ranges, positions and related-file filtering."""
from pathlib import Path
import json
import sys

project = Path(sys.argv[1])


def send(message):
    body = json.dumps(message).encode()
    sys.stdout.buffer.write(f"Content-Length: {len(body)}\r\n\r\n".encode() + body)
    sys.stdout.buffer.flush()


while True:
    headers = {}
    while True:
        line = sys.stdin.buffer.readline()
        if not line:
            raise SystemExit(0)
        if line in (b"\r\n", b"\n"):
            break
        name, value = line.decode().split(":", 1)
        headers[name.lower()] = value.strip()
    message = json.loads(sys.stdin.buffer.read(int(headers["content-length"])))
    method = message.get("method")
    if method == "exit":
        break
    if "id" not in message:
        continue
    if method == "initialize":
        result = {"capabilities": {"textDocumentSync": 1, "definitionProvider": True,
                                   "documentSymbolProvider": True, "referencesProvider": True}}
    elif method == "textDocument/documentSymbol":
        result = [{"name": "average", "kind": 12,
                   "range": {"start": {"line": 1, "character": 0}, "end": {"line": 3, "character": 3}},
                   "selectionRange": {"start": {"line": 1, "character": 15}, "end": {"line": 1, "character": 19}}}]
    elif method == "textDocument/definition":
        params = message["params"]
        position = params["position"]
        unicode_file = params["textDocument"]["uri"].endswith("/symbol.lua")
        result = []
        if not unicode_file or position == {"line": 1, "character": len('local result = "é" .. ')}:
            result = [{"uri": path.as_uri(), "range": {"start": {"line": 0, "character": 0},
                                                      "end": {"line": 2, "character": 3}}}
                      for path in (project / "helper.lua", project.parent / "outside.lua", project / ".env")]
    elif method == "textDocument/references":
        result = []
        params = message["params"]
        if params["position"] == {"line": 1, "character": 15} and params["context"] == {"includeDeclaration": False}:
            result = [{"uri": path.as_uri(), "range": {"start": {"line": row, "character": 0},
                                                      "end": {"line": row, "character": 3}}}
                      for path, row in ((project / "main.lua", 4), (project / "caller.lua", 0),
                                        (project / "blocked.lua", 0), (project.parent / "outside.lua", 0))]
    else:
        result = None
    send({"jsonrpc": "2.0", "id": message["id"], "result": result})
