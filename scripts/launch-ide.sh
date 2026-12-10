#!/bin/sh
set -eu
mentor_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
mentor_ide=${NVIM_MENTOR_IDE:-"$(dirname -- "$mentor_root")/vimwok-ide"}
if [ -z "${NVIM_MENTOR_IDE:-}" ] && [ ! -d "$mentor_ide" ]; then
    mentor_ide="$HOME/Workspace/tools/nvim-ide-ws/dev/nvim-ide"
fi
mentor_profile="$mentor_root/dev/ide"
python3 "$mentor_root/scripts/prepare-ide.py" "$mentor_root" "$mentor_ide" "$mentor_profile"
export NVIM_APPNAME="$(basename -- "$mentor_ide")"
export NVIM_MENTOR_DIR="$mentor_root"
export XDG_CONFIG_HOME="$(dirname -- "$mentor_ide")"
export XDG_DATA_HOME="$mentor_profile/data"
export XDG_STATE_HOME="$mentor_profile/state"
export XDG_CACHE_HOME="$mentor_profile/cache"
exec nvim "$@"
