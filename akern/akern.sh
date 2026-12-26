#!/usr/bin/env bash
# akern.sh: an agent kernel in bash. README.md tells the story of how it is built.
#
# The kernel is one pipeline. Every event goes through every actor, in order,
# and ends in the session file, and on stdout as a person reads it (show.sh).
# An actor passes every event on, and says its own on fd 3, the bus: a file,
# which input.sh, at the head of the pipeline, follows. An event is a JSON
# object whose first key is "type"; they travel one per line, so a glob on the
# start of a line routes them. Events: docs/events.md.
#
#   akern.sh [SESSION [VIEW]]   resumes SESSION if it exists; starts a new one if none
#   VIEW.jq is how stdout reads, show.jq if none; acp.sh asks for acp.jq
# Exits 1 if its last run ended in an error (the provider failed), so a parent
# can tell a sub-agent that gave up from one that is done.
# The environment says the rest:
#   AKERN_PROVIDER  openai (if unset), anthropic, claude, or echo (no key needed): providers/NAME.sh
#   AKERN_MODEL     the model; the provider's default if unset
#   AKERN_EFFORT    how hard it thinks: low, medium, high…; likewise
#   AKERN_SHELL     what runs its commands; bash if unset
# To change one, end akern, and run it again on the same session.

[[ ${1-} == -h || ${1-} == --help ]] && { sed -n '2,/^$/s/^# \{0,1\}//p' "$0"; exit; }

exec 3>&- 4>&-             # close inherited fds 3 and 4 to free them
export AKERN_SESSION=${1:-$(mktemp "${TMPDIR:-/tmp}/akern-session-XXXXXX")}
mkdir -p "$AKERN_SESSION.d" && exec 3>"$AKERN_SESSION.d/bus" # the bus: fd 3, empty, in every actor
. "$(dirname "$(readlink -f "$0")")/lib.sh" # and with it, the bus's lock: fd 4 (-f: on PATH, $0 is a symlink)

start=0 # where this kernel's events begin
[[ -f $session ]] && start=$(($(wc -c <"$session")))

"$here/input.sh" | "$here/inbox.sh" | "$here/model.sh" | "$here/tools.sh" | tee -a "$session" | "$here/show.sh" "${2:-show}"
status=$?

# How this kernel's last run ended, not one before it, resumed.
last=$(tail -c +$((start + 1)) "$session" | grep '^{"type":"run_end"' | tail -n 1)
((status == 0)) && [[ $last == *'"reason":"error"'* ]] && status=1
exit "$status"
