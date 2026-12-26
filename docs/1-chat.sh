#!/usr/bin/env bash
# Chapter 1: someone to talk to. Each line you type goes into the session file
# as a user message; the whole file goes to a provider, whose text streams to
# the screen and whose result goes into the file as the next message.
#   docs/1-chat.sh [session.jsonl]     AKERN_PROVIDER, AKERN_MODEL: as for akern-bash
akern=$(cd "$(dirname "$0")/../akern-bash" && pwd) # the providers
session=${1:-session.jsonl}
provider=$akern/providers/${AKERN_PROVIDER:-openai}.sh

while IFS= read -r text; do
    jq -nc --arg t "$text" '{type:"message", message:{role:"user", content:[{type:"text", text:$t}]}}' >>"$session"
    while IFS= read -r line; do
        case $line in
            '{"type":"text_delta"'*) jq -j .text <<<"$line" ;;
            '{"type":"result"'*) jq -c '{type:"message", message}' <<<"$line" >>"$session" && echo ;;
        esac
    done < <(jq -sc --arg m "${AKERN_MODEL-}" '{model:$m, messages:map(select(.type == "message").message)}' \
        "$session" | "$provider")
done
