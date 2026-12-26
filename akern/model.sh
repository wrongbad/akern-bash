#!/usr/bin/env bash
# model: asks the model. A turn starts when the inbox says continue, and runs
# the provider in a worker, so the actor keeps listening and can stop it on
# preempt.
# Keeps the context, S.d/context.jsonl: what the model is sent, one message per
# line, a file it can edit. What is new is added only as a turn starts, so an
# edit made meanwhile loses none of it. Keeps a copy after each turn that does
# not fail; one that does goes back to it, once, and the model hears why.
#   printf '%s\n' '{"type":"message","source":"inbox","message":{"role":"user","content":[{"type":"text","text":"hi"}]}}' '{"type":"continue"}' | akern/model.sh
. "$(dirname "$0")/lib.sh"

run=0 turn=0 pid= # pid: the provider of the turn in flight
ctx=$session.d/context.jsonl
system=$("$here/system-prompt.sh") # made once, at the start

# Resuming: the file as the model left it, and what came after the last turn
# started (new: not in the file yet); without the file, every message.
mapfile -t new < <(jq -Rnc --arg kept "$([[ -e $ctx ]] && echo 1)" 'reduce (inputs | fromjson?) as $e ([];
    if $e.type == "turn_start" and $kept != "" then [] elif $e.type == "message" then . + [$e.message] else . end) | .[]' "$session" 2>/dev/null)

# interrupted MESSAGE: what answers it, if its calls will get no other answer: APIs require one.
interrupted() {
    jq -c '[.content[] | select(.type == "tool_use") | {type:"tool_result", tool_use_id:.id, is_error:false,
        content:[{type:"text", text:"[interrupted: its result is not here]"}]}]
        | select(. != []) | {role:"user", content:.}' <<<"$1"
}
((${#new[@]})) && answers=$(interrupted "${new[-1]}") && [[ $answers ]] && new+=("$answers")

# The context, read. Content may be a plain string, as one writes by hand.
context='
    def blocks: if type == "string" then [{type:"text", text:.}] else . end;
    [inputs | select(test("\\S")) | fromjson
        | .content |= (blocks | map(if .type == "tool_result" then .content |= blocks else . end))]'

start_turn() {
    local from why= request=$session.d/request.json program=$here/providers/$provider.sh
    ((turn++))
    put '{type:"turn_start",run:$r,turn:$t}' --argjson r "$run" --argjson t "$turn"
    [[ -s $ctx && $(tail -c 1 "$ctx") ]] && echo >>"$ctx"
    ((${#new[@]})) && printf '%s\n' "${new[@]}" >>"$ctx"
    new=()
    if [[ ! $provider =~ ^[A-Za-z0-9_-]+$ || ! -x $program ]]; then
        why="no provider: akern/providers/$provider.sh"
    elif ! why=$(jq -Rnc --arg model "$model" --arg effort "$effort" --arg session "$session" --arg system "$system" \
        --arg shell "$shell" --slurpfile tools "$here/tools.json" "$context"' as $messages | {$model, $effort, $session, $system,
            $messages, tools:($tools[0] | map(.description |= sub("AKERN_SHELL"; $shell)))}' \
        "$ctx" 2>&1 >"$request"); then
        why=${why#jq: error (at *): }
    fi
    if [[ $why ]]; then
        exec {from}< <(jq -nc --arg m "$why" '{type:"error",where:"provider",message:$m},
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
    local line result= error=
    while IFS= read -r line; do
        case $line in
            '{"type":"result"'*) result=$line ;;
            '{"type":"error"'*) error=$(jq -r .message <<<"$line"); say "$line" ;;
            '{'*) say "$line" ;;
        esac
    done
    if [[ ! $result ]]; then
        error="provider exited without a result"
        put '{type:"error",where:"provider",message:$m}' --arg m "$error"
        result='{"stop":"error","message":{"content":[]}}'
    fi
    local out # the message and turn_end, said at once; a result that will not read is an error
    out=$(jq -c --argjson run "$run" --argjson turn "$turn" '
        if .stop != "tool_use" then .message.content |= map(select(.type != "tool_use")) else . end
        | (select(.message.content | length > 0)
           | {type:"message", source:"assistant", run:$run, turn:$turn, message}),
          {type:"turn_end", run:$run, turn:$turn, stop, usage, limit}' <<<"$result" 2>/dev/null) || {
        put '{type:"error",where:"provider",message:"the provider'"'"'s result is not a result"}'
        out="{\"type\":\"turn_end\",\"run\":$run,\"turn\":$turn,\"stop\":\"error\"}"
    }
    [[ $out == *'"stop":"error"'* ]] && go_back "$error"
    say "$out"
}

# go_back WHY: a failed turn goes back to the last that did not, and the model hears
# why. Once: the copy is used up, so a second failure in a row ends the run.
go_back() {
    [[ -e $ctx.ok ]] && mv "$ctx" "$ctx.failed" && mv "$ctx.ok" "$ctx" || return
    interrupted "$(tail -n 1 "$ctx")" >>"$ctx"
    put '{type:"send",content:$c}' --arg c "[your next turn failed: ${1:-no reason given}. The context is back to before it; what failed is in $ctx.failed]"
}

while IFS= read -r line; do
    printf '%s\n' "$line" # pass it on
    case $line in
        '{"type":"hello"'*) put '{type:"system",content:$c}' --arg c "$system" ;; # in the session, too
        '{"type":"run_start"'*)
            [[ $line =~ \"run\":([0-9]+) ]] && run=${BASH_REMATCH[1]} turn=0 ;;
        '{"type":"message"'*) message=$(jq -c .message <<<"$line") && new+=("$message") ;;
        '{"type":"continue"'*) start_turn ;;
        '{"type":"preempt"'*) stop_provider ;;
        '{"type":"turn_end"'*)
            pid=
            [[ $line == *'"stop":"error"'* ]] ||
                { cat "$ctx"; ((${#new[@]})) && printf '%s\n' "${new[@]}"; } >"$ctx.ok" ;;
        '{"type":"exit"'*) stop_provider; exit ;;
    esac
done
wait # run alone: let the turn finish
