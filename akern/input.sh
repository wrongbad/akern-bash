#!/usr/bin/env bash
# input: the head of the pipeline, where every line comes in. What is typed
# goes onto the bus: a plain line is a send; a line starting with { is a
# command, put as is with its type first; at the end of stdin, eof. And the bus
# comes down the pipeline: every event anyone says, in order, until exit.
#   echo hi | akern/input.sh       (run alone: what is typed, to stdout)
. "$(dirname "$0")/lib.sh"

# typed: each line typed, onto the bus. At a terminal, read -e edits the line
# with readline (arrows, Home, End, word moves; its echo goes to stderr, the
# terminal, not down the pipeline), and up and down go through what was typed
# before, in this session, resumed too.
typed() {
    local edit=()
    if [[ -t 0 ]]; then
        edit=(-e)
        set -o history
        while IFS= read -r line; do history -s -- "$line"; done < <(jq -Rr 'fromjson?
            | select(.type == "send" and (.content | type) == "string" and (.content | contains("\n") | not)) | .content' \
            "$session" 2>/dev/null | tail -n 500)
    fi
    while IFS= read "${edit[@]}" -r line || [[ $line ]]; do
        [[ ${edit[*]} && $line ]] && history -s -- "$line"
        case $line in
            '') ;;
            '{'*) line=$(jq -c '{type} + .' <<<"$line" 2>/dev/null) && say "$line" ||
                put '{type:"error",where:"command",message:"invalid JSON"}' ;;
            *) put '{type:"send",content:$c}' --arg c "$line" ;;
        esac
    done
    say '{"type":"eof"}'
}
[[ ${scratch-} ]] && { typed; exit; } # run alone: no bus to follow

[[ -t 0 ]] && t=true || t=false # a person typing, at a terminal: show.jq gives them a prompt
put '{type:"hello",session:$s,provider:$p,model:$m,typing:$t}' --arg s "$session" --arg p "$provider" --arg m "$model" --argjson t $t
typed <&0 & # beside the bus, while it lasts
typing=$!
exec {bus}< <(exec tail -n +1 -f "$session.d/bus")
tailing=$!

while IFS= read -r -u "$bus" line; do
    printf '%s\n' "$line"
    [[ $line == '{"type":"exit"'* ]] && break
done
kill "$typing" "$tailing" 2>/dev/null # the bus has ended
