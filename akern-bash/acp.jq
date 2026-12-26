# acp.jq: the event stream as an ACP client reads it: akern-bash.sh's stdout, by
# show.sh, for acp.sh. It remembers the prompts to answer, whether a run is open
# or about to be, and how the last one ended. A prompt is answered when all is
# settled, jobs included, as clients do not listen after the answer; or, stopped
# or failed, when the run ends.
def rpc($r): {jsonrpc:"2.0"} + $r;
def update($u): rpc({method:"session/update", params:{sessionId:.session, update:$u}});
def unused: {input:0, output:0, cache_read:0, cache_write:0};

foreach (inputs | fromjson? // empty) as $e ({asked: [], used: unused};
  .out = []
  | if $e.type == "hello" then .session = $e.session
    elif $e.type == "rpc" then
      if $e.method == "session/prompt" then .asked += [$e.id] | .open = true | .stop = "end_turn"
      elif $e.method == "session/cancel" then .stop = "cancelled"
      elif $e.method == "initialize" then .out = [rpc({id:$e.id, result:{protocolVersion:1, agentCapabilities:{}}})]
      elif $e.method == "session/new" and (.new | not) then .new = true | .out = [rpc({id:$e.id, result:{sessionId:.session}})]
      elif $e.id != null then .out = [rpc({id:$e.id, error:{code:-32601, message:"no \($e.method) here (and one session a process)"}})]
      else . end
    elif $e.type == "text_delta" then .out = [update({sessionUpdate:"agent_message_chunk", content:{type:"text", text:$e.text}})]
    elif $e.type == "tool_start" then
      .out = [update({sessionUpdate:"tool_call", toolCallId:$e.call, title:($e.input.command // $e.name), kind:"execute", status:"in_progress", rawInput:$e.input})]
    elif $e.type == "block" then
      .out = [update({sessionUpdate:"tool_call_update", toolCallId:$e.call, status:(if $e.block.status == "exit 0" then "completed" else "failed" end),
          content:[$e.block.content[] | select(.type == "text") | {type:"content", content:.}]})]
    elif $e.type == "run_start" then .open = true | .error = "the provider failed"
    elif $e.type == "error" then .error = $e.message | if $e.where == "send" then .open = false | .stop = null else . end
    elif $e.type == "turn_end" then .used = reduce ($e.usage // {} | to_entries[]) as $u (.used; .[$u.key] += $u.value)
    elif $e.type == "run_end" then .open = false | if .stop != "cancelled" then .stop = {done:"end_turn", aborted:"cancelled"}[$e.reason] else . end
    else . end
  | if (.open | not) and ($e.type == "settled" or .stop != "end_turn") then
      .out += [rpc({id:.asked[]} + if .stop then {result:{stopReason:.stop, usage:(.used | {totalTokens:add,
          inputTokens:.input, outputTokens:.output, cachedReadTokens:.cache_read, cachedWriteTokens:.cache_write})}}
        else {error:{code:-32603, message:.error}} end)]
      | .asked = [] | .used = unused
    else . end;
  .out[] | tojson + "\n")
