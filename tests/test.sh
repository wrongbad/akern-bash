#!/usr/bin/env bash
# tests/test.sh: acp.sh's tests, in parallel. No network, no key: the echo
# provider. The tests of the rest are akern-tests, the same for every akern.
#   tests/test.sh [-v] [-l] [NAME...]
#     NAME   run only these tests (NAME, or NAME_*)
#     -v     verbose (or TEST_VERBOSE=1): on failure, show the test's log and
#            session, and keep the temp dir
#     -l     list the tests
# Each test runs in a background job, in its own temp dir (its TMPDIR too), and
# every kernel it starts runs in a process group of its own, as in a terminal;
# a test ends by killing its own groups, and nothing else.
((BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] >= 404)) || { echo "tests: need bash 4.4 or later" >&2; exit 2; }
set -u
TESTS=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(dirname "$TESTS")
AKERN=$REPO/akern
exec 3>&- 4>&- # a kernel's fds, if this runs in one
unset AKERN_SESSION AKERN_MODEL AKERN_EFFORT OPENAI_API_KEY OPENAI_BASE_URL OPENAI_MODEL \
    ANTHROPIC_API_KEY ANTHROPIC_BASE_URL ANTHROPIC_MODEL
export AKERN_PROVIDER=echo NO_COLOR=1
TIMEOUT=${TEST_TIMEOUT:-60} # seconds, for any one test
VERBOSE=
[[ ${TEST_VERBOSE:-0} != 0 ]] && VERBOSE=1
INT_IGNORED=$(trap -p INT) # inherited, before this script sets its own

# ---------------------------------------------------------------- helpers
# These run inside a test: T is its directory, and the current directory.

fail() { printf '%s\n' "$*" >"$T/fail"; exit 1; }
skip() { printf '%s\n' "$*" >"$T/skip"; exit 0; }

# now: NOW, in milliseconds (bash 5: exact; 4.4: to the second, so SLACK).
SLACK=0
[[ ${EPOCHREALTIME-} ]] || SLACK=1000
now() {
    if [[ ${EPOCHREALTIME-} ]]; then
        local t=${EPOCHREALTIME/[.,]/}
        NOW=$((10#$t / 1000))
    else
        NOW=$((SECONDS * 1000))
    fi
}
# nap: a tenth of a second, without a fork: a read that times out on a fifo
# no one writes (NAP, opened by run_test).
nap() { read -r -t 0.1 -u "$NAP" _ 2>/dev/null; :; }

# until_ SECONDS CMD...: polls CMD until it succeeds; false at the deadline.
until_() {
    local end
    now
    end=$((NOW + $1 * 1000))
    shift
    until "$@"; do
        now
        ((NOW < end)) || return 1
        nap
    done
}

# check FILE EXPR [MESSAGE]: EXPR, a jq expression over $e (FILE's events, the
# lines that read as JSON objects), must be true. Helpers: of(TYPE), the events
# of a type; text, a tool_result's or a message's text.
JQDEFS='def of($t): [$e[] | select(.type == $t)];
    def text: if type == "array" then map(text) | join("") elif type == "object" then
        (if .type == "text" then .text elif .content then .content | text else "" end) else tostring end;'
check() {
    jq -Rne "[inputs | fromjson? | objects] as \$e | $JQDEFS $2" "$1" >/dev/null 2>&1 ||
        fail "${3:-$2}"
}
# has FILE EXPR: some event in FILE satisfies EXPR (a jq condition on the event).
has() { jq -Rne "[inputs | fromjson? | objects | select($2)] | length > 0" "$1" >/dev/null 2>&1; }
# count FILE EXPR
count() { jq -Rn "[inputs | fromjson? | objects | select($2)] | length" "$1" 2>/dev/null; }
# get FILE JQ: JQ over $e, raw
get() { jq -Rnr "[inputs | fromjson? | objects] as \$e | $JQDEFS $2" "$1" 2>/dev/null; }

# valid FILE: every line is a JSON object whose first key is type.
valid() {
    local bad
    bad=$(jq -Rnr '[inputs | try (fromjson | type == "object" and (keys_unsorted[0] == "type")) catch false]
        | if length == 0 then "empty" else (index(false) // empty) + 1 end' "$1" 2>&1)
    [[ ! $bad ]] || fail "${1##*/}: line $bad is not a JSON event (or the file is empty)"
}

# procs PGID: the processes of a group, on one line (for a failure's message;
# ps is slow on macOS, so the polls use kill -0).
procs() { ps -A -o pid=,pgid=,command= | awk -v g="$1" '$2 == g { $2 = ""; printf "%s; ", $0 }'; }
gone() { ! kill -0 "$1" 2>/dev/null; }
# empty PGID: no process left in the group.
empty() { ! kill -0 -- "-$1" 2>/dev/null; }
# pids_gone FILE: every pid in FILE has ended.
pids_gone() { local p; for p in $(<"$1"); do gone "$p" || return 1; done; }
# lines N FILE: FILE has N lines
lines() { [[ -f $2 && $(wc -l <"$2") -eq $1 ]]; }

# kernel NAME [PROGRAM]: starts akern.sh (or PROGRAM) $T/NAME in a process group
# of its own (PG), stdin a fifo this test holds open on fd IN.
kernel() {
    local s=$T/$1
    rm -f "$s.in" && mkfifo "$s.in" || fail "mkfifo"
    set -m
    "$AKERN/${2:-akern.sh}" "$s" <"$s.in" >"$s.stdout" 2>"$s.stderr" &
    PG=$!
    set +m
    echo "$PG" >>"$T/pgids"
    exec {IN}>"$s.in"
}
type_() { printf '%s\n' "$@" >&"$IN"; }
alive() { kill -0 "$PG" 2>/dev/null; }
dead() { ! alive; }

# wait_for S EXPR [SECONDS]: until an event of S satisfies EXPR; fails at the
# deadline, or at once if the kernel has gone.
wait_for() {
    local end
    now
    end=$((NOW + ${3:-20} * 1000))
    until has "$1" "$2"; do
        now
        ((NOW < end)) || fail "no event ($2) in ${3:-20}s"
        if [[ ${PG-} ]] && dead && ! has "$1" "$2"; then fail "kernel gone, and no event ($2)"; fi
        nap
    done
}

# finish [SECONDS]: ends stdin, and the kernel must exit, with status 0, and
# leave nothing running in its group.
finish() {
    exec {IN}>&-
    until_ "${1:-10}" dead || fail "the kernel did not exit within ${1:-10}s of eof"
    wait "$PG"
    local rc=$?
    ((rc == 0)) || fail "the kernel exited $rc"
    until_ 4 empty "$PG" || fail "left running: $(procs "$PG")"
}

# a tool_use line for the echo provider: one call with this input
call() { printf '!@shell %s' "$(jq -nc "$@")"; }

# ---------------------------------------------------------------- tests
TESTS_ALL=(acp acp_job acp_cancel acp_error)

rpc() { # ID METHOD [TEXT]: a request
    jq -nc --argjson id "$1" --arg m "$2" --arg t "${3-}" '{jsonrpc:"2.0", id:$id, method:$m,
        params:(if $m == "session/prompt" then {sessionId:"s", prompt:[{type:"text", text:$t}]} else {} end)}'
}
ACP='def said: [$e[] | .params.update? | select(.sessionUpdate == "agent_message_chunk") | .content.text] | join("");'
t_acp() { # the handshake, a prompt, a call; run by a symlink, as akern is
    ln -s "$AKERN/acp.sh" acp
    AKERN=$T kernel s acp
    type_ "$(rpc 1 initialize)" "not JSON" "$(rpc 2 session/new)" "$(rpc 3 session/new)" "$(rpc 4 session/load)" \
        '{"jsonrpc":"2.0","id":5,"method":"session/prompt","params":{"prompt":[{"type":"text","text":"hi"},{"type":"resource_link","name":"f","uri":"file:///f"}]}}'
    wait_for s.stdout '.id == 5'
    type_ "$(rpc 6 session/prompt '!echo a; exit 3')"
    wait_for s.stdout '.id == 6'
    finish
    jq -e . s.stdout >/dev/null || fail "not only JSON on stdout"
    check s.stdout 'all($e[]; .jsonrpc == "2.0") and $e[0].result.protocolVersion == 1 and ($e[1].result.sessionId | length > 0)
        and ($e[2:4] | map(.error.code)) == [-32601, -32601]' "not the handshake, then two errors"
    check s.stdout "$ACP"'said | startswith("echo: file:///f ")' "the link was not sent as its uri"
    check s.stdout '[$e[] | select(.id == 5 or .id == 6) | .result.stopReason] == ["end_turn", "end_turn"]' "not two answers"
    check s.stdout '[$e[] | .params.update? | select(.status) | [.toolCallId, .status, .title // .content[0].content.text]] | group_by(.[0]) | map(map(.[1:]))
        | sort == [[["in_progress","echo a"],["completed","[exit 0]\na\n"]], [["in_progress","exit 3"],["failed","[exit 3]\n"]]]' "not two calls, and how they ended"
}
t_acp_job() { # a prompt is answered once its jobs have ended, and the model has said so
    kernel s acp.sh
    type_ "$(rpc 1 session/prompt "$(call '{command:"sleep 5; echo job-out", wait:0}')")"
    wait_for s.stdout '.id == 1'
    finish
    check s.stdout "$ACP"'($e[-1] | .id == 1 and .result.stopReason == "end_turn") and (said | contains("has ended] [exit 0] job-out"))' \
        "answered before the job's result"
}
t_acp_cancel() { # a cancel kills the call; with only a job running, it ends the wait, and the job goes on
    local cancel='{"jsonrpc":"2.0","method":"session/cancel","params":{}}'
    kernel s acp.sh
    type_ "$(rpc 1 session/prompt '!sleep 40')"
    wait_for s.stdout '.params.update?.status? == "in_progress"'
    type_ "$cancel"
    wait_for s.stdout '.id == 1 and .result.stopReason == "cancelled"' 10
    type_ "$(rpc 2 session/prompt "$(call --arg f "$T/go" '{command:"until [ -e \($f) ]; do sleep 0.1; done", wait:0}')")"
    until_ 15 grep -q '"run_end","run":2' "$T"/tmp/akern-session-?????? || fail "the second run did not end"
    type_ "$cancel"
    wait_for s.stdout '.id == 2 and .result.stopReason == "cancelled"' 10
    [[ $(count s.stdout '.params.update?.status? == "completed"') == 0 ]] || fail "the job did not go on"
    touch go
    type_ "$(rpc 3 session/prompt hello)"
    wait_for s.stdout '.id == 3 and .result.stopReason == "end_turn"'
    finish
    check s.stdout "$ACP"'said | contains("echo: hello") and contains("has ended] [exit 0]")' "not the next answer, and the job's"
}
t_acp_error() { # the provider's error answers the prompt; one the model got over does not
    AKERN_PROVIDER=nope kernel s acp.sh
    type_ "$(rpc 1 session/prompt hi)"
    wait_for s.stdout '.id == 1'
    type_ '{"jsonrpc":"2.0","id":2,"method":"session/prompt","params":{"prompt":[]}}'
    wait_for s.stdout '.id == 2'
    exec {IN}>&-
    until_ 10 empty "$PG" || fail "left running: $(procs "$PG")"
    check s.stdout '[$e[].error.message] == ["no provider: akern/providers/nope.sh", "nothing to send"]' "not the two errors: $(<s.stdout)"
    printf '%s\n' '{"type":"rpc","id":1,"method":"session/prompt"}' '{"type":"run_start","run":1}' '{"type":"error","where":"provider","message":"old"}' \
        '{"type":"run_end","run":1,"reason":"done"}' '{"type":"settled"}' '{"type":"rpc","id":2,"method":"session/prompt"}' \
        '{"type":"run_start","run":2}' '{"type":"run_end","run":2,"reason":"error"}' | "$AKERN/show.sh" acp >out.jsonl
    check out.jsonl '$e[0].result.stopReason == "end_turn" and $e[1].error.message == "the provider failed"' "an old error, answered: $(<out.jsonl)"
}

# ---------------------------------------------------------------- runner

usage() { sed -n '2,12s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; }
selected=()
for arg; do
    case $arg in
        -v) VERBOSE=1 ;;
        -l) printf '%s\n' "${TESTS_ALL[@]}"; exit 0 ;;
        -h | --help) usage; exit 0 ;;
        -*) usage >&2; exit 2 ;;
        *)
            found=
            for t in "${TESTS_ALL[@]}"; do # each test once, however many names select it
                [[ $t == $arg || $t == ${arg}_* ]] || continue
                found=1
                [[ " ${selected[*]-} " == *" $t "* ]] || selected+=("$t")
            done
            [[ $found ]] || { echo "tests: no test named $arg (-l lists them)" >&2; exit 2; }
            ;;
    esac
done
((${#selected[@]})) || selected=("${TESTS_ALL[@]}")
for need in jq ps awk mkfifo; do
    command -v "$need" >/dev/null || { echo "tests: needs $need" >&2; exit 2; }
done

tmp=${TMPDIR:-/tmp}
ROOT=$(mktemp -d "${tmp%/}/akern-tests.XXXXXX") || exit 2
declare -A job=() started=()

# Kills every process group this run started: tests, their kernels.
killall_groups() {
    local pg name
    for name in "${!job[@]}"; do
        kill -KILL -- "-${job[$name]}" 2>/dev/null
        [[ -f $ROOT/$name/pgids ]] && while read -r pg; do kill -KILL -- "-$pg" 2>/dev/null; done <"$ROOT/$name/pgids"
    done
    job=()
}
failed=0
at_exit() {
    killall_groups
    if [[ $VERBOSE && $failed != 0 ]]; then
        echo "kept: $ROOT"
    else
        rm -rf -- "$ROOT"
    fi
}
trap at_exit EXIT
trap 'trap - INT TERM HUP; echo "tests: interrupted" >&2; exit 130' INT TERM HUP

# run_test NAME: in a background job of its own.
run_test() {
    T=$ROOT/$1
    export TMPDIR=$T/tmp
    trap 'pgs=$(cat "$T/pgids" 2>/dev/null); for pg in $pgs; do kill -KILL -- "-$pg" 2>/dev/null; done' EXIT
    cd "$T" || exit 1
    mkfifo nap && exec {NAP}<>nap && rm nap || exit 1
    declare -F "t_$1" >/dev/null || fail "no function t_$1"
    "t_$1"
    exit 0
}

start=$SECONDS
passed=0 skipped=0
report() { # NAME STATUS [REASON]
    case $2 in
        PASS) echo "PASS $1${VERBOSE:+ ($((SECONDS - started[$1]))s)}"; ((passed++)) ;;
        SKIP) echo "SKIP $1: $3"; ((skipped++)) ;;
        *)
            echo "FAIL $1: $3${VERBOSE:+ ($((SECONDS - ${started[$1]:-$SECONDS}))s)}"
            ((failed++))
            if [[ $VERBOSE ]]; then
                local f
                sed 's/^/    | /' "$ROOT/$1/log" 2>/dev/null | tail -n 30
                for f in "$ROOT/$1"/*; do
                    [[ -f $f && $f != */log && $f != */fail && $f != */pgids && ! -p $f ]] || continue
                    echo "    -- ${f##*/}"
                    tail -n 25 "$f" | cut -c1-240 | sed 's/^/    | /'
                done
            fi
            ;;
    esac
}

for name in "${selected[@]}"; do
    mkdir -p "$ROOT/$name/tmp"
    set -m
    (run_test "$name") </dev/null >"$ROOT/$name/log" 2>&1 &
    job[$name]=$!
    set +m
    started[$name]=$SECONDS
done

while ((${#job[@]})); do
    for name in "${!job[@]}"; do
        pid=${job[$name]}
        if kill -0 "$pid" 2>/dev/null; then
            ((SECONDS - started[$name] <= TIMEOUT)) && continue
            kill -KILL -- "-$pid" 2>/dev/null
            [[ -f $ROOT/$name/pgids ]] && while read -r pg; do kill -KILL -- "-$pg" 2>/dev/null; done <"$ROOT/$name/pgids"
            wait "$pid" 2>/dev/null
            unset 'job[$name]'
            report "$name" FAIL "timed out after ${TIMEOUT}s"
            continue
        fi
        wait "$pid"
        rc=$?
        unset 'job[$name]'
        empty "$pid" || kill -KILL -- "-$pid" 2>/dev/null # what the test left in its own group
        if [[ -s $ROOT/$name/skip ]]; then
            report "$name" SKIP "$(<"$ROOT/$name/skip")"
        elif [[ -s $ROOT/$name/fail ]]; then
            report "$name" FAIL "$(<"$ROOT/$name/fail")"
        elif ((rc != 0)); then
            report "$name" FAIL "exited $rc: $(tail -n 1 "$ROOT/$name/log")"
        else
            report "$name" PASS
        fi
    done
    ((${#job[@]})) && sleep 0.1
done

echo "$passed passed, $failed failed, $skipped skipped, in $((SECONDS - start))s"
((failed == 0))
