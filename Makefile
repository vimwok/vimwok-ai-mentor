.PHONY: test check format test-live test-terminal test-ide

test:
	python3 tests/run.py

check:
	stylua --check lua plugin tests/*.lua scripts/*.lua examples/*.lua
	python3 -c 'import pathlib; [compile(p.read_text(), str(p), "exec") for folder in ("tests", "scripts") for p in pathlib.Path(folder).glob("*.py")]'
	sh -n scripts/launch-ide.sh
	git diff --check

format:
	stylua lua plugin tests/*.lua scripts/*.lua examples/*.lua

test-live:
	MENTOR_LIVE=1 nvim --headless -u NONE -i NONE -n -l scripts/check-live.lua "$(CURDIR)/.env"

test-terminal:
	python3 tests/terminal.py

test-ide:
	python3 tests/terminal.py --ide "$(HOME)/Workspace/tools/nvim-ide-ws/dev/nvim-ide"
