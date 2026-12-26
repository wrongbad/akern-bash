#!/usr/bin/env bash
# anthropic: a provider for Anthropic's Messages API. Streams the reply.
#   AKERN_PROVIDER=anthropic akern/akern.sh     needs ANTHROPIC_API_KEY for api.anthropic.com
# The model is AKERN_MODEL, else ANTHROPIC_MODEL, else claude-opus-5-6;
# AKERN_EFFORT is its effort; ANTHROPIC_BASE_URL, if set, is where it goes. It
# asks for adaptive thinking, server-side fallbacks and prompt caching.
# An overloaded or rate-limited API, a 5xx, a failed connection or an error
# about in-flight requests is tried again, before the stream says anything
# (post.sh).
# On SIGTERM it stops the request and gives back what it has said so far.
set -u
here=$(cd "$(dirname "$0")" && pwd)
stopped= child=
trap 'stopped=1; [[ $child ]] && kill "$child" 2>/dev/null' TERM
base=${ANTHROPIC_BASE_URL:-https://api.anthropic.com}
base=${base%/}
longest=1800 # seconds: it waits 1, 2, 4… for a busy server, and gives up past this

IFS= read -r request

fail() { # MESSAGE: says it, and the result of a failed turn
    jq -nc --arg m "anthropic: $1" '{type:"error", where:"provider", message:$m},
        {type:"result", stop:"error", message:{role:"assistant", content:[]}}'
    exit 0
}
[[ $base == https://api.anthropic.com && ! ${ANTHROPIC_API_KEY-} ]] && fail "ANTHROPIC_API_KEY is not set"

# A thinking block holds only for the very conversation it was thought in, and
# the model may edit that: what no longer holds is dropped, not refused.
body=$(jq -c -L "$here" --arg fallback "${ANTHROPIC_MODEL:-claude-opus-5-6}" 'include "anthropic";
    {model:(if .model != "" then .model else $fallback end), max_tokens:64000, stream:true,
     system, messages:(.messages | api_messages("")), tools,
     thinking:{type:"adaptive", block_binding:{prefix_mismatch_behavior:"drop_block"}},
     fallbacks:"default", cache_control:{type:"ephemeral"}}
    + if .effort != "" then {output_config:{effort}} else {} end' <<<"$request" 2>&1) || fail "${body#jq: error (at *): }"
model=$(jq -r .model <<<"$body")
headers=('content-type: application/json' 'anthropic-version: 2026-10-21'
    'anthropic-beta: server-side-fallback-2026-07-01,thinking-binding-controls-2026-08-01')

# The stream: thinking as a thinking block starts, a text_delta for each piece
# of text as it comes; then, apart, a line with what the stream left:
# {"type":"result","s":STATE}. post.sh sends it, and adds the HTTP status as a
# last line; the key and the body go to it on stdin, not as arguments. A
# message_start or a ping says nothing yet: an error after them is tried again.
exec {sse}< <(exec "$here/post.sh" --longest "$longest" --hold '^ ?\{"type": *"(message_start|ping)"' "$base/v1/messages" \
    --speed-limit 1 --speed-time 300 2>&1 \
    < <(printf '%s\n' "${headers[@]}" "x-api-key: ${ANTHROPIC_API_KEY-}" '' "$body"))
child=$!
[[ $stopped ]] && kill "$child" 2>/dev/null # SIGTERM came before there was a child to stop
result=
while IFS= read -r line; do
    case $line in
        '{"type":"result"'*) result=$line ;;
        *) printf '%s\n' "$line" ;;
    esac
done < <(jq -nRc --unbuffered -L "$here" <&"$sse" 'include "anthropic";
    foreach ((inputs | rtrimstr("\r")), null) as $l (fresh + {status:0, body:""};
        if $l == null then .emit = [{type:"result", s:del(.emit)}]
        elif $l | startswith("data:") then (($l[5:] | fromjson?) // null) as $e
            | if $e then step($e) else .emit = [] end
        elif $l | startswith("x-event: ") then .emit = [$l[9:] | fromjson] # from post.sh
        elif $l | startswith("x-status: ") then .status = ($l[10:] | tonumber? // 0) | .emit = []
        elif $l == "" or ($l | test("^(:|event:|id:|retry:)")) then .emit = []
        else .body += $l + "\n" | .emit = [] end; # not the stream: an error body, or curl
        .emit[])')

limit=null
[[ $result && ! $stopped ]] && limit=$(printf '%s\n' "${headers[@]}" "x-api-key: ${ANTHROPIC_API_KEY-}" |
    "$here/limit.sh" "$(jq -r .session <<<"$request")" "$model" "$base/v1/models/$model" .max_input_tokens)

# The turn's end, from what the stream left.
jq -c -L "$here" --arg stopped "$stopped" --argjson limit "$limit" 'include "anthropic";
    (fresh + {status:0, body:""} + (.s // {})) as $s
    | (if $s.done then $s | stop_name elif $stopped != "" then "aborted" else "error" end) as $stop
    | ($s.error // ($s.body | fromjson? | .error?) // null) as $e
    | if $stop == "error" then {type:"error", where:"provider", message:("anthropic: "
        + ($e.message // ($s.body | rtrimstr("\n") | select(. != ""))
           // if $s.status >= 400 then "HTTP \($s.status)" else "the stream ended without a reply" end))}
      else empty end,
      {type:"result", stop:$stop, message:{role:"assistant",
        content:(if $stop == "error" then [] else $s | content($stop == "aborted"; "") end)},
       usage:($s | usage), $limit}' <<<"${result:-"{}"}"
