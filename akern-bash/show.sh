#!/usr/bin/env bash
# show [VIEW]: the events as a person reads them, stdin to stdout: the kernel's
# last stage, after the session file. show.jq says how, or VIEW.jq; in color only
# on a terminal.
#   … | tee -a "$session" | akern-bash/show.sh
[[ -t 1 && ! ${NO_COLOR-} ]] && tty=true || tty=false
exec jq --unbuffered -nRrj --argjson tty $tty -f "$(dirname "$0")/${1:-show}.jq"
