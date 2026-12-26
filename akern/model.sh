#!/usr/bin/env bash
# model: asks the model. A turn starts when the inbox says continue, and runs
# the provider in a worker, so the actor keeps listening and can stop it on
# preempt.
# Keeps the context, S.d/context.jsonl: what the model is sent, one message per
# line, a file it can edit. What is new is added only as a turn starts, so a
# message is always sent at least once, whatever a command does to the file
# meanwhile. When a request is rejected (a bad edit, or more than fits), the
# context goes back to the last that was not, with what came since, its long
# texts cut and its images left out.
#   printf '%s\n' '{"type":"message","source":"inbox","message":{"role":"user","content":[{"type":"text","text":"hi"}]}}' '{"type":"continue"}' | akern/model.sh
. "$(dirname "$0")/lib.sh"

run=0 turn=0 pid= # pid: the provider of the turn in flight
ctx=$session.d/context.jsonl
system=$("$here/system-prompt.sh") # made once, at the start
rm -f "$ctx.ok" # the last context a provider took; since: every message after it

# Resuming: the file as the model left it, and what came after the last turn
# started (new: not in the file yet); without the file, every message.
mapfile -t since < <(jq -Rc 'fromjson? | select(.type == "message") | .message' "$session" 2>/dev/null)
new=("${since[@]}")
[[ -e $ctx ]] && mapfile -t new < <(jq -Rnc 'reduce (inputs | fromjson?) as $e ([];
    if $e.type == "continue" then [] elif $e.type == "message" then . + [$e.message] else . end) | .[]' "$session" 2>/dev/null)

# The context, read. Every tool_use is answered in the message after it: one
# whose session ended while it ran, or whose result was edited away, is
# answered here, as interrupted.
context='
    def message: try fromjson catch error("not JSON")
        | if type != "object" or (.role | . != "user" and . != "assistant") then error("not a message: its role is user or assistant") else . end
        | .content |= if type == "string" then [{type:"text", text:.}]
            elif type == "array" and all(.[]; type == "object" and has("type")) then . else error("its content is not a string, or blocks") end;
    def context: [inputs | select(test("\\S")) | input_line_number as $n
        | try message catch error("context.jsonl, line \($n): \(.)")];
    def interrupted($ids): [$ids[] | {type:"tool_result", tool_use_id:., is_error:false,
        content:[{type:"text", text:"[interrupted: its result is not here]"}]}];
    def answered: reduce .[] as $m ({out:[], open:[]};
        .open as $open
        | if $m.role == "user" then
              ([$m.content[] | select(.type == "tool_result") | .tool_use_id]) as $have
              | .out += [$m | .content = interrupted($open - $have) + .content] | .open = []
          else
              (if $open == [] then . else .out += [{role:"user", content:interrupted($open)}] end)
              | .out += [$m] | .open = [$m.content[] | select(.type == "tool_use") | .id]
          end)
        | .out + (if .open == [] then [] else [{role:"user", content:interrupted(.open)}] end);'

start_turn() {
    local from why rejected=false request=$session.d/request.json program=$here/providers/$provider.sh
    ((turn++))
    put '{type:"turn_start",run:$r,turn:$t}' --argjson r "$run" --argjson t "$turn"
    [[ -s $ctx && $(tail -c 1 "$ctx") ]] && echo >>"$ctx"
    ((${#new[@]})) && printf '%s\n' "${new[@]}" >>"$ctx"
    new=()
    cp "$ctx" "$ctx.sent"
    if [[ ! $provider =~ ^[A-Za-z0-9_-]+$ || ! -x $program ]]; then
        why="no provider: akern/providers/$provider.sh"
    elif ! why=$(jq -Rnc --arg model "$model" --arg effort "$effort" --arg session "$session" --arg system "$system" \
        --arg shell "$shell" --slurpfile tools "$here/tools.json" "$context"'{$model, $effort, $session, $system,
            messages:(context | answered), tools:($tools[0] | map(.description |= sub("AKERN_SHELL"; $shell)))}' \
        "$ctx.sent" 2>&1 >"$request"); then
        why=${why#jq: error (at *): } rejected=true
    fi
    if [[ $why ]]; then
        exec {from}< <(jq -nc --arg m "$why" --argjson r $rejected '{type:"error",where:"provider",message:$m,rejected:$r},
            {type:"result",stop:"error",message:{content:[]}}')
    else
        exec {from}< <(bare "$program" <"$request")
    fi
    pid=$!
    relay <&"$from" >/dev/null & # workers say on fd 3; stdout is the next actor's
    exec {from}<&-
}

# SIGTERM asks the provider for a result with what it has so far; SIGKILL if not.
stop_provider() {
    [[ $pid ]] || return 0
    kill -TERM "$pid" 2>/dev/null
    { sleep 2 && kill -KILL "$pid"; } >/dev/null 2>&1 &
}

# Worker: the provider's lines onto the bus, then its result as the turn's
# assistant message and turn_end. Only a tool_use stop keeps its calls.
relay() {
    local line result=
    while IFS= read -r line; do
        case $line in
            '{"type":"result"'*) result=$line ;;
            '{"type":"error"'*) say "$line"; [[ $line == *'"rejected":true'* ]] && back "$(jq -r .message <<<"$line")" ;;
            '{'*) say "$line" ;;
        esac
    done
    if [[ ! $result ]]; then
        put '{type:"error",where:"provider",message:"provider exited without a result"}'
        result='{"stop":"error","message":{"content":[]}}'
    fi
    local out # the message and turn_end, said at once; a result that will not read is an error
    out=$(jq -c --argjson run "$run" --argjson turn "$turn" '
        if .stop != "tool_use" then .message.content |= map(select(.type != "tool_use")) else . end
        | (select(.message.content | length > 0)
           | {type:"message", source:"assistant", run:$run, turn:$turn, message}),
          {type:"turn_end", run:$run, turn:$turn, stop, usage}' <<<"$result" 2>/dev/null) || {
        put '{type:"error",where:"provider",message:"the provider'"'"'s result is not a result"}'
        out="{\"type\":\"turn_end\",\"run\":$run,\"turn\":$turn,\"stop\":\"error\"}"
    }
    say "$out"
}

# back WHY: what was sent was rejected: the context goes back, and the model
# is told; or not, if that changes nothing: then the run ends. A message that
# came since may be the reason (a huge log, a bad image), so it is made small.
back() {
    {
        cat "$ctx.ok" 2>/dev/null
        printf '%s\n' "${since[@]}" | jq -c --arg d "$session.d/calls/" --arg r "$ctx.rejected" '
            def short($whole): if .type == "image" then {type:"text", text:"[an image, left out: it is in \($whole)]"}
                elif .type == "text" and (.text | length) > 2000
                then .text = "\(.text[:1000])\n[cut: \(.text | length) characters, all of them in \($whole)]" else . end;
            .content |= map(if .type == "tool_result"
                then ($d + (.tool_use_id | gsub("[^A-Za-z0-9_-]"; "_")) + ".out") as $whole | .content |= map(short($whole))
                else short($r) end)'
    } >"$ctx.back"
    cmp -s "$ctx.back" "$ctx.sent" && return
    mv "$ctx" "$ctx.rejected"
    mv "$ctx.back" "$ctx"
    put '{type:"reverted",message:"your context was rejected: \($why). It is back to the last that was not, with what came since, long texts cut and images left out. What was rejected is in \($r)"}' \
        --arg why "$1" --arg r "$ctx.rejected"
}

while IFS= read -r line; do
    printf '%s\n' "$line" # pass it on
    case $line in
        '{"type":"hello"'*) put '{type:"system",content:$c}' --arg c "$system" ;; # in the session, too
        '{"type":"run_start"'*)
            [[ $line =~ \"run\":([0-9]+) ]] && run=${BASH_REMATCH[1]} turn=0 ;;
        '{"type":"message"'*) message=$(jq -c .message <<<"$line") && new+=("$message") since+=("$message") ;;
        '{"type":"continue"'*) start_turn ;;
        '{"type":"preempt"'*) stop_provider ;;
        '{"type":"reverted"'*) mapfile -t -s "$(cat "$ctx.ok" 2>/dev/null | wc -l)" since <"$ctx" ;;
        '{"type":"turn_end"'*)
            pid=
            [[ $line == *'"stop":"error"'* || $line == *'"stop":"aborted"'* ]] ||
                { mv "$ctx.sent" "$ctx.ok" && since=("${new[@]}"); } ;; # the provider took it
        '{"type":"exit"'*) stop_provider; exit ;;
    esac
done
wait # run alone: let the turn finish
