#!/usr/bin/env python3
"""Exercise actual keypresses in an isolated tmux Neovim, optionally with VimWok IDE."""
from http.server import ThreadingHTTPServer
from pathlib import Path
import argparse
import json
import os
import shlex
import shutil
import subprocess
import tempfile
import threading
import time

import run as fixtures

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--ide", type=Path, help="VimWok IDE checkout (uses copied plugin caches)")
    args = parser.parse_args()
    work = ROOT / "dev" / ("ide-terminal" if args.ide else "terminal")
    work.mkdir(parents=True, exist_ok=True)
    server = ThreadingHTTPServer(("127.0.0.1", 0), fixtures.Handler)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    tmux = ["tmux", "-S", str(work / "tmux.sock"), "-f", "/dev/null"]
    socket = work / "nvim.sock"
    socket.unlink(missing_ok=True)
    project = work / "project"
    project.mkdir(exist_ok=True)
    subprocess.run(["git", "init", "-q", str(project)], check=True)
    source = "local function average(xs)\n  local total = 0\n  return total / #xs\nend\nreturn average\n"
    path = project / "main.lua"
    path.write_text(source)
    env = os.environ.copy()
    env.pop("OPENAI_API_KEY", None)
    env.update(XDG_DATA_HOME=str(work / "data"), XDG_STATE_HOME=str(work / "state"),
               XDG_CACHE_HOME=str(work / "cache"), MENTOR_TEST_KEY="test-key-not-real")
    cmd = ["nvim", "--listen", str(socket), "-i", "NONE", "-n"]
    if args.ide:
        env.update(NVIM_APPNAME=args.ide.name, XDG_CONFIG_HOME=str(args.ide.parent), NVIM_MENTOR_DIR=str(ROOT))
        cache = work / "data" / args.ide.name / "lazy"
        cache.mkdir(parents=True, exist_ok=True)
        for item in (Path.home() / ".local/share/nvim/lazy").iterdir():
            if item.is_dir() and not (cache / item.name).exists():
                shutil.copytree(item, cache / item.name, symlinks=True, ignore=shutil.ignore_patterns(".git"))
    else:
        cmd += ["-u", "NONE", "--cmd", "filetype plugin on", "--cmd", "set rtp^=" + str(ROOT), "--cmd", 'lua require("mentor").setup()']
    cmd += [str(path)]
    checks = []

    def remote(code):
        expression = "luaeval('" + code.replace("'", "''") + "')"
        return subprocess.check_output(["nvim", "--headless", "-u", "NONE", "-i", "NONE", "--server", str(socket),
                                        "--remote-expr", expression], text=True, timeout=5).strip()

    def wait(predicate, message):
        until = time.monotonic() + 10
        while time.monotonic() < until:
            try:
                if predicate():
                    return
            except subprocess.CalledProcessError:
                pass
            time.sleep(.04)
        raise AssertionError(message)

    def keys(*values):
        subprocess.run([*tmux, "send-keys", "-t", "mentor", *values], check=True)

    def capture(name):
        remote('vim.cmd("redraw")')
        time.sleep(.12)
        text = subprocess.check_output([*tmux, "capture-pane", "-p", "-t", "mentor"], text=True)
        (work / (name + ".txt")).write_text(text)
        return text

    def passed(name):
        checks.append(name)
        print("PASS " + name, flush=True)

    try:
        subprocess.run([*tmux, "new-session", "-d", "-s", "mentor", "-x", "120", "-y", "40", "-c", str(project),
                        shlex.join(cmd)], env=env, check=True)
        wait(lambda: socket.exists() and remote('vim.v.vim_did_enter == 1 and vim.bo.filetype == "lua"') == "true", "IDE startup")
        original = remote('vim.fn.sha256(table.concat(vim.api.nvim_buf_get_lines(0,0,-1,false),"\\n"))')
        source_buf = int(remote("vim.api.nvim_get_current_buf()"))
        if args.ide:
            assert remote('package.loaded["mentor"] == nil and vim.fn.exists(":Mentor") == 2') == "true"
            keys("Space", "m", "f")
            wait(lambda: remote('require("mentor.ui").current ~= nil') == "true", "lazy preview")
            assert remote('require("mentor")._state.config.provider.env_file') == str(ROOT / ".env")
            assert remote('require("mentor.chat").visible() ~= nil') == "true"
            assert not fixtures.requests
            keys("Escape")
            wait(lambda: remote('require("mentor.ui").current == nil') == "true", "close lazy preview")
            passed("IDE lazy loading and local .env configuration; preview sends nothing")
        settings = {"provider": {"endpoint": f"http://127.0.0.1:{server.server_port}/responses", "allow_insecure_localhost": True,
                                 "api_key_env": "MENTOR_TEST_KEY"}, "limits": {"cooldown_ms": 1}, "observer": {"debounce_ms": 50}}
        settings_lua = 'vim.json.decode([=[' + json.dumps(settings) + ']=])'
        remote('require("mentor").setup(' + settings_lua + ')')
        remote("vim.api.nvim_win_set_cursor(0,{3,2})")
        if args.ide:
            keys("Space", "c", "m", "h")
        else:
            keys(":Mentor hint", "Enter")
        wait(lambda: remote('require("mentor.ui").current ~= nil') == "true", "preview")
        screen = capture("preview")
        assert "L3:" in screen and "total / #xs" in screen, screen
        assert "y send" in screen, screen
        assert not fixtures.requests
        keys("y")
        wait(lambda: remote('require("mentor")._state.last.text ~= nil') == "true", "stream response")
        assert len(fixtures.requests) == 1
        screen = capture("answer")
        assert "Що станеться" in screen, screen
        assert remote(f'vim.bo[{source_buf}].modified') == "false"
        passed("actual consent key and streamed Ukrainian hint leave source untouched")
        keys("h")
        wait(lambda: remote('require("mentor.ui").current ~= nil and require("mentor")._state.last.opts.level == "hint"') == "true", "hint escalation")
        assert len(fixtures.requests) == 1
        keys("y")
        wait(lambda: remote('require("mentor")._state.last.text ~= nil') == "true", "second hint")
        assert len(fixtures.requests) == 2
        remote('vim.api.nvim_win_set_cursor(require("mentor.ui").current.win,{6,0})')
        keys("Enter")
        wait(lambda: remote('require("mentor.ui").current == nil') == "true", "return to source")
        assert int(remote("vim.api.nvim_get_current_buf()")) == source_buf
        assert int(remote("vim.api.nvim_win_get_cursor(0)[1]")) == 3
        passed("hint escalation requires consent; Enter returns to cited source line")
        remote("vim.api.nvim_win_set_cursor(0,{2,0})")
        if args.ide:
            keys("V", "j", "Space", "c", "m", "r")
        else:
            keys("V", "j", ":Mentor review", "Enter")
        wait(lambda: remote('require("mentor.ui").current ~= nil') == "true", "visual preview")
        assert remote('require("mentor")._state.last.snapshot.context.first') == "2"
        assert remote('require("mentor")._state.last.snapshot.context.last') == "3"
        capture("selection")
        keys("Escape")
        wait(lambda: remote('require("mentor.ui").current == nil') == "true", "visual cancel")
        passed("visual key mapping limits context to the selected lines")
        remote('require("mentor").set_mode("active")')
        remote('vim.diagnostic.set(vim.api.nvim_create_namespace("terminal-fixture"),0,{{lnum=2,col=0,severity=1,message="Check empty input"}})')
        wait(lambda: remote('#vim.api.nvim_buf_get_extmarks(0,require("mentor.observer").ns,0,-1,{}) > 0') == "true", "local indicator")
        screen = capture("active")
        assert "Mentor" in screen
        keys("i")
        wait(lambda: remote('vim.fn.mode() == "i"') == "true", "insert mode")
        time.sleep(.15)
        assert remote('vim.fn.mode() == "i" and require("mentor.ui").current == nil') == "true"
        keys("Escape")
        assert len(fixtures.requests) == 2
        assert remote('vim.fn.sha256(table.concat(vim.api.nvim_buf_get_lines(0,0,-1,false),"\\n"))') == original
        assert path.read_text() == source
        passed("active diagnostics preserve focus, insert mode and source without API calls")
        remote('require("mentor").set_mode("silent")')
        if args.ide:
            keys(":KeymapHelp uk", "Enter")
            wait(lambda: remote('vim.api.nvim_buf_get_lines(0,0,-1,false)[2]:find("Довідка",1,true) ~= nil') == "true",
                 "key reference")
            legend = remote('table.concat(vim.api.nvim_buf_get_lines(0,0,-1,false),"\\n")')
            assert "<leader>m · Ментор" in legend and "<leader>ms" in legend
            keys("q")
            wait(lambda: int(remote("vim.api.nvim_get_current_buf()")) == source_buf, "legend closed")
        remote("vim.api.nvim_win_set_cursor(0,{3,9})")
        if args.ide:
            keys("Space", "m", "f")
        else:
            keys(":Mentor function", "Enter")
        wait(lambda: remote('require("mentor.ui").current ~= nil') == "true", "function context preview")
        assert remote('require("mentor")._state.last.snapshot.context.target.name') == "average"
        assert len(fixtures.requests) == 2
        keys("y")
        wait(lambda: remote('require("mentor.chat").visible().turns[1].complete == true') == "true", "chat answer")
        screen = capture("chat")
        assert "average" in screen and "Що станеться" in screen and "Ctrl-S" in screen, screen
        assert int(remote("vim.api.nvim_get_current_buf()")) == source_buf
        if args.ide:
            assert "Перевірка" in screen and "### Перевірка" not in screen, screen
            assert "**Що станеться**" not in screen, screen
            assert "• Додайте приклад." in screen, screen
        keys(":Mentor chat", "Enter")
        wait(lambda: remote('vim.fn.mode() == "i" and vim.bo.filetype == "mentor-input"') == "true", "composer")
        keys("What about nil?", "Enter", "Show one case.", "C-s")
        wait(lambda: remote('require("mentor.ui").current ~= nil') == "true", "follow-up preview")
        assert len(fixtures.requests) == 3
        keys("y")
        wait(lambda: remote('require("mentor.chat").visible().turns[2].complete == true') == "true", "follow-up answer")
        body = json.loads(fixtures.requests[-1]["body"]["input"])
        assert body["developer_question"] == "What about nil?\nShow one case."
        assert len(body["recent_dialogue"]) == 1
        keys("Tab")
        wait(lambda: remote('vim.bo.filetype == "mentor-chat"') == "true", "transcript")
        if args.ide:
            keys("Space", "d", "r")
            wait(lambda: remote("vim.wo.conceallevel") == "0", "raw Mentor Markdown")
            keys("Space", "d", "r")
            wait(lambda: remote("vim.wo.conceallevel") == "3", "formatted Mentor Markdown")
        remote('vim.fn.search("Що станеться", "b")')
        keys("Enter")
        wait(lambda: int(remote("vim.api.nvim_get_current_buf()")) == source_buf, "jump from citation")
        assert remote("vim.api.nvim_win_get_cursor(0)[1]") == "3"
        passed("function shortcut, sidebar, multiline follow-up and source navigation")
        if args.ide:
            note = project / "notes.md"
            note.write_text("### Markdown fixture\n")
            remote('vim.cmd.edit("notes.md")')
            assert remote("vim.wo.conceallevel") == "0"
            keys("Space", "d", "r")
            wait(lambda: remote("vim.wo.conceallevel") == "3", "formatted Markdown file")
            # The regular Markdown renderer debounces redraws.
            time.sleep(.2)
            keys("Space", "d", "r")
            wait(lambda: remote("vim.wo.conceallevel") == "0", "raw Markdown file")
            remote(f"vim.api.nvim_set_current_buf({source_buf})")
            passed("Mentor renders Markdown by default; Space dr toggles chat and ordinary Markdown separately")
        remote("vim.api.nvim_win_set_cursor(0,{3,9})")
        if args.ide:
            keys("Space", "m", "w")
        else:
            keys(":Mentor write", "Enter")
        wait(lambda: remote('vim.fn.mode() == "i" and vim.wo.winbar:find("Код для файла",1,true) ~= nil') == "true",
             "write composer")
        keys("Створи функцію Фібоначчі.", "C-s")
        wait(lambda: remote('require("mentor.ui").current ~= nil') == "true", "write consent")
        assert remote('require("mentor")._state.last.snapshot.insert_after') == "4"
        keys("y")
        wait(lambda: remote('require("mentor.chat").visible().turns[3].snippet ~= nil') == "true", "code proposal")
        assert remote(f'vim.bo[{source_buf}].modified') == "false"
        keys("Tab")
        wait(lambda: remote('vim.bo.filetype == "mentor-chat"') == "true", "proposal in transcript")
        keys("p")
        wait(lambda: remote('require("mentor.ui").current ~= nil') == "true", "insertion preview")
        screen = capture("insert")
        assert "після L4" in screen and "local function fibonacci(n)" in screen, screen
        assert remote(f'vim.bo[{source_buf}].modified') == "false"
        keys("q")
        wait(lambda: remote('require("mentor.ui").current == nil') == "true", "insertion cancelled")
        assert remote(f'vim.bo[{source_buf}].modified') == "false"
        if args.ide:
            keys("Space", "m", "i")
        else:
            keys("p")
        wait(lambda: remote('require("mentor.ui").current ~= nil') == "true", "insertion re-opened")
        keys("y")
        wait(lambda: int(remote("vim.api.nvim_get_current_buf()")) == source_buf, "source after insertion")
        assert remote("vim.api.nvim_get_current_line()") == "local function fibonacci(n)"
        assert remote("vim.api.nvim_win_get_cursor(0)[1]") == "6"
        assert path.read_text() == source
        keys("u")
        wait(lambda: remote('vim.fn.sha256(table.concat(vim.api.nvim_buf_get_lines(0,0,-1,false),"\\n"))') == original,
             "one undo restores source")
        passed("write proposal, exact preview, cancellation, explicit insertion and single undo")
        subprocess.run([*tmux, "resize-window", "-t", "mentor", "-x", "60", "-y", "18"], check=True)
        time.sleep(.1)
        assert int(remote('vim.api.nvim_win_get_width(vim.fn.bufwinid(require("mentor.chat").visible().transcript))')) < 50
        keys(":Mentor toggle", "Enter")
        wait(lambda: remote('require("mentor.chat").visible() == nil') == "true", "hide sidebar")
        keys(":Mentor status", "Enter")
        wait(lambda: remote('require("mentor.ui").current ~= nil') == "true", "small terminal")
        assert int(remote('vim.api.nvim_win_get_width(require("mentor.ui").current.win)')) <= 56
        capture("small-terminal")
        keys("Escape")
        passed("mentor window fits a 60 by 18 terminal")
        (work / "report.json").write_text(json.dumps({"passed": True, "ide": bool(args.ide), "checks": checks}, indent=2) + "\n")
    except Exception:
        screen = subprocess.run([*tmux, "capture-pane", "-p", "-t", "mentor"], text=True, capture_output=True)
        (work / "failure.txt").write_text(screen.stdout + screen.stderr)
        raise
    finally:
        subprocess.run([*tmux, "kill-server"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        server.shutdown()


if __name__ == "__main__":
    main()
