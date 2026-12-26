#!/usr/bin/env bash
# acp: akern-bash as an agent for another program (Omnigent, an editor), over the
# Agent Client Protocol, version 1: JSON-RPC, one message per line, on stdin and
# stdout. Each message goes in as an rpc event, then as the command it stands
# for, if any; acp.jq, in place of show.jq, answers. When the client is gone, so
# is everything here. One session, in the directory it is started in.
#   akern-bash/acp.sh      (the environment says the rest, as for akern-bash.sh)
jq -nRc --unbuffered '(inputs | fromjson? | select(.method?) | {type:"rpc", id, method},
    if .method == "session/prompt" then {type:"send", content:[.params.prompt[]? | {type:"text", text:(.text // .uri // "[\(.type)]")}]}
    elif .method == "session/cancel" then {type:"abort"} else empty end), {type:"exit"}' |
    "$(dirname "$(readlink -f "$0")")/akern-bash.sh" "" acp
