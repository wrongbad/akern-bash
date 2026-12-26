#!/usr/bin/env bash
# tools: runs every tool call an assistant message asks for, each in a worker.
# Kills one on cancel (the inbox decides which), and all at exit, or on a signal.
# Each runs in a session of its own, so killing its process group kills all it
# started, and the model, told the group of one that goes on as a job, can do so
# too. And it has no terminal, where asking for a password would wait for good.
#   echo '{"type":"message","source":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"shell","input":{"command":"date"}}]}}' | akern/tools.sh
. "$(dirname "$0")/lib.sh"

huge=10000000 # bytes of output: more than any context holds, so it is not even read
declare -A running=() # call id: its process group, once it is known; else ?
mkdir -p "$session.d/calls"
detach=(setsid)
command -v setsid >/dev/null || detach=(perl -MPOSIX -e 'setsid; exec @ARGV') # macOS has none

# kill_call ID: SIGTERM to its group, and 2 seconds on, SIGKILL to what is left.
# One that has not started yet is killed as it does. $c.killed says it was us.
kill_call() {
    : >"$(calls "$1").killed"
    [[ ${running[$1]} == '?' ]] && return
    kill -TERM -- "-${running[$1]}" 2>/dev/null
    { sleep 2; kill -KILL -- "-${running[$1]}"; } >/dev/null 2>&1 &
}
kill_all() { for id in "${!running[@]}"; do kill_call "$id"; done; }
trap 'kill_all; exit 130' INT
trap 'kill_all; exit 143' TERM
trap 'kill_all; exit 129' HUP

# job_after SECONDS ID: says the call goes on as a job, if it still runs then,
# and has not gone on as one already ($c.job: a message sent it). The sleep
# runs in the foreground, as a background one would ignore Ctrl-C; its stderr
# is muted, as when the call ends and kills it, bash says "Terminated: 15".
job_after() {
    local c
    c=$(calls "$2")
    { { sleep "$1"; } 2>/dev/null; [[ -e $c.status || -e $c.job ]] || { : >"$c.job"; put '{type:"job",call:$id}' --arg id "$2"; }; } &
}

# Worker: one call, from its tool_start to its block. Past its wait, a timer
# says it goes on as a job.
run_call() {
    local id name cmd wait c status= pid= timer= start=$SECONDS
    { read -r id; read -r name; read -r wait; } < <(jq -r '.id, .name, (.input.wait // "")' <<<"$1")
    cmd=$(jq -r '.input.command // ""' <<<"$1")
    c=$(calls "$id")
    rm -f "$c.status" "$c.job"
    if [[ $name != shell ]]; then
        echo "no tool named $name" >"$c.out" && status="not run"
    elif [[ ! $cmd ]]; then
        echo "no command given" >"$c.out" && status="not run"
    else
        { trap - INT QUIT; bare "${detach[@]}" "$shell" -c "$cmd"; } >"$c.out" 2>&1 </dev/null & # bash has & ignore them
        pid=$!
    fi
    put '{type:"tool_start",call:$c.id} + (if $pid == "" then {} else {pid:($pid | tonumber)} end) + {name:$c.name,input:$c.input}' \
        --argjson c "$1" --arg pid "$pid"
    if [[ $pid ]]; then
        [[ $wait ]] && { job_after "$wait" "$id"; timer=$!; }
        wait "$pid" 2>/dev/null
        status=$?
        [[ -e $c.killed ]] && ((status > 128)) && status=killed || status="exit $status"
        echo "$status" >"$c.status"
        [[ $timer ]] && pkill -P "$timer" sleep # the timer's sleep, never the timer: it may hold the lock
    fi
    # What it printed: an image, text, or neither: then only its size, and where it is.
    local media size out
    media=$(media "$c.out") size=$(($(wc -c <"$c.out"))) # $((…)): wc pads
    if ((size > huge)); then
        out=$(jq -nc --arg t "[$status]"$'\n'"[$size bytes, not shown. It is in $c.out]" '[{type:"text", text:$t}]')
    elif [[ $media ]]; then
        out=$(base64 <"$c.out" | tr -d '\n' | jq -Rsc --arg h "[$status]"$'\n'"[$media, $size bytes]" --arg m "$media" \
            '[{type:"text", text:$h}, {type:"image", source:{type:"base64", media_type:$m, data:.}}]')
    else
        out=$(jq -Rsc --arg st "$status" --arg size "$size" --arg out "$c.out" '
            (contains("\u0000") or ((split("\ufffd") | length - 1) * 8 > length)) as $binary
            | [{type:"text", text:"[\($st)]\n\(if $binary then "[\($size) bytes, not text, not shown. It is in \($out)]" else . end)"}]' "$c.out")
    fi
    say "$(jq -c --arg id "$id" --arg name "$name" --arg st "$status" --arg file "$c.out" --argjson ran $((SECONDS - start)) '{type:"block",
        call:$id, output:$file, block:{type:"tool_result", tool_use_id:$id, is_error:false, content:., name:$name, status:$st, ran:$ran}}' <<<"$out")"
}

# media FILE: an image's media type, by its first bytes; nothing for anything else.
media() {
    case $(head -c 12 "$1" | od -An -tx1 | tr -d ' \n') in
        89504e470d0a1a0a*) echo image/png ;;
        ffd8ff*) echo image/jpeg ;;
        47494638[37]961*) echo image/gif ;;
        52494646????????57454250*) echo image/webp ;; # RIFF, its size, WEBP
    esac
}

while IFS= read -r line; do
    printf '%s\n' "$line" # pass it on
    case $line in
        '{"type":"message","source":"assistant"'*)
            while IFS= read -r call; do
                id=$(jq -r .id <<<"$call")
                running[$id]='?'
                rm -f "$(calls "$id").killed"
                run_call "$call" >/dev/null & # workers say on fd 3; stdout is the next actor's
            done < <(jq -c '.message.content[] | select(.type == "tool_use")' <<<"$line") ;;
        '{"type":"tool_start"'*)
            [[ $line =~ $CALL,'"pid":'([0-9]+) ]] || continue
            id=${BASH_REMATCH[1]} running[$id]=${BASH_REMATCH[2]}
            [[ -e $(calls "$id").killed ]] && kill_call "$id" ;;
        '{"type":"job"'*) [[ $line =~ $CALL ]] && : >"$(calls "${BASH_REMATCH[1]}").job" ;; # its timer need not say so too
        '{"type":"cancel"'*) [[ $line =~ $CALL && ${running[${BASH_REMATCH[1]}]-} ]] && kill_call "${BASH_REMATCH[1]}" ;;
        '{"type":"block"'*) [[ $line =~ $CALL ]] && unset 'running[${BASH_REMATCH[1]}]' ;;
        '{"type":"exit"'*)
            kill_all
            exit ;;
    esac
done
wait # run alone: let the calls finish
