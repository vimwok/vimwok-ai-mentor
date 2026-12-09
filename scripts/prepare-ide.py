#!/usr/bin/env python3
"""Copy an installed plugin cache into the isolated development profile."""
from pathlib import Path
import shutil
import sys

root, ide, work = (Path(arg).resolve() for arg in sys.argv[1:4])
assert (root / "lua/mentor/init.lua").is_file(), "Mentor checkout not found"
assert (ide / "lua/plugins/mentor.lua").is_file(), "Use the feature/mentor-local IDE branch"
source = Path.home() / ".local/share/nvim/lazy"
destination = work / "data" / ide.name / "lazy"
destination.mkdir(parents=True, exist_ok=True)
if source.is_dir():
    for item in source.iterdir():
        if item.is_dir() and not (destination / item.name).exists():
            shutil.copytree(item, destination / item.name, symlinks=True,
                            ignore=shutil.ignore_patterns(".git"))
