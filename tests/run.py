#!/usr/bin/env python3
"""Offline end-to-end checks with real Neovim, Git, curl and a loopback SSE server."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import json
import os
import subprocess
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
requests = []
lock = threading.Lock()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def do_GET(self):
        with lock:
            body = json.dumps({"requests": requests}).encode()
        self.send_response(200)
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        with lock:
            requests.append({"path": self.path, "body": body,
                             "authenticated": self.headers.get("Authorization") == "Bearer test-key-not-real"})
        if self.path.startswith("/error/"):
            self.send_response(int(self.path.rsplit("/", 1)[1]))
            self.end_headers()
            self.wfile.write(b'{"error":{"message":"untrusted private remote message"}}')
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        text = "Що станеться на L3, якщо список порожній?"
        if body.get("instructions", "").find("Explain this enclosing function's purpose") != -1:
            text = "### Перевірка\n\n**Що станеться** на L3, якщо список порожній?\n\n- Додайте приклад."
        if "Propose the requested standalone top-level code" in body.get("instructions", ""):
            text = "Ітеративний варіант.\n\n```lua\nlocal function fibonacci(n)\n  local a, b = 0, 1\n  for _ = 1, n do\n    a, b = b, a + b\n  end\n  return a\nend\n```"
        try:
            if self.path == "/malformed":
                self.wfile.write(b'data: {not json}\n\n')
                return
            if self.path == "/chat":
                self.wfile.write(('data: ' + json.dumps({"choices": [{"delta": {"content": text}}]}) + '\n\n').encode())
                self.wfile.write(b'data: [DONE]\n\n')
                return
            delta = ('event: response.output_text.delta\r\ndata: ' + json.dumps(
                {"type": "response.output_text.delta", "delta": text}, ensure_ascii=False) + '\r\n\r\n').encode()
            # Byte-sized writes exercise UTF-8 and JSON boundaries through actual curl pipes.
            for i in range(0, len(delta), 3):
                self.wfile.write(delta[i:i + 3])
                self.wfile.flush()
                if self.path == "/slow":
                    time.sleep(.02)
            if self.path == "/truncated":
                return
            if self.path == "/incomplete":
                self.wfile.write(b'data: {"type":"response.incomplete"}\n\n')
                return
            if self.path == "/slow":
                time.sleep(.3)
            self.wfile.write(b'data: {"type":"response.completed","response":{"usage":{"input_tokens":80,"output_tokens":20}}}\n\n')
        except (BrokenPipeError, ConnectionResetError):
            pass


def main():
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    with tempfile.TemporaryDirectory(prefix="mentor-tests-") as directory:
        work = Path(directory)
        project = work / "project"
        project.mkdir()
        subprocess.run(["git", "init", "-q", str(project)], check=True)
        fixtures = {
            "main.lua": "-- learning fixture\nlocal function mean(xs)\n  return xs[1] / #xs\nend\nreturn mean\n",
            "helper.lua": "local function total(xs)\n  return #xs\nend\nreturn total\n",
            "caller.lua": "return mean({1})\n",
            "symbol.lua": 'local one = 1\nlocal result = "é" .. one\n',
            "blocked.lua": "return 'must never be sent'\n",
            "ignored.lua": "return 'git ignored'\n",
            ".env": "OPENAI_API_KEY=private-project-key\n",
            "key.pem": "PRIVATE KEY FILE\n",
            ".gitignore": "ignored.lua\n",
            ".mentorignore": "blocked.lua\nprivate/\n",
        }
        for name, value in fixtures.items():
            (project / name).write_text(value)
        (project / "private").mkdir()
        (project / "private" / "code.lua").write_text("return 1\n")
        (work / "outside.lua").write_text("return 'outside'\n")
        (project / "escape.lua").symlink_to(work / "outside.lua")
        (project / "escape-dir").symlink_to(work, target_is_directory=True)
        (project / "nested").mkdir()
        (project / "nested/package.json").write_text('{}')
        (project / "nested/main.lua").write_text("return 1\n")
        (work / "key.env").write_text("export MENTOR_TEST_KEY='test-key-not-real' # comment\n")
        env = os.environ.copy()
        env.pop("OPENAI_API_KEY", None)
        env.update(MENTOR_ROOT=str(ROOT), MENTOR_WORK=str(work),
                   MENTOR_FIXTURE=str(project), MENTOR_SERVER=f"http://127.0.0.1:{server.server_port}",
                   XDG_STATE_HOME=str(work / "state"), XDG_DATA_HOME=str(work / "data"),
                   XDG_CACHE_HOME=str(work / "cache"))
        result = subprocess.run(["nvim", "--headless", "-u", "NONE", "-i", "NONE", "-n", "-l", str(ROOT / "tests/spec.lua")],
                                env=env, text=True, capture_output=True, timeout=90)
        print(result.stdout + result.stderr, end="")
        server.shutdown()
        return result.returncode


if __name__ == "__main__":
    raise SystemExit(main())
