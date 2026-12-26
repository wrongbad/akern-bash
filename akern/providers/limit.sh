#!/usr/bin/env bash
# limit: the tokens a model's context holds, if its server says, else null.
# Asked once in a session: S.d/limit keeps the model, and the answer.
#   limit.sh SESSION MODEL URL JQ <HEADERS     JQ: finds it in what URL gives, for $model
file=$1.d/limit
if [[ $(head -n 1 "$file" 2>/dev/null) != "$2" ]]; then
    limit=$(curl -sf --max-time 10 "$3" -H @- | jq --arg model "$2" "$4" 2>/dev/null)
    printf '%s\n' "$2" "${limit:-null}" >"$file"
fi
tail -n 1 "$file"
