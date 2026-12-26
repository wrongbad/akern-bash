#!/usr/bin/env bash
# system-prompt.sh: prints the system prompt: all of what the model is told, but
# for its one tool (tools.json). The model actor runs it once, when it starts.
here=$(cd "$(dirname "$0")" && pwd)
akern=$here/akern.sh

# The directories from the repository's root down to here; outside one, only here.
dirs=() dir=$PWD repo=none
while :; do
    dirs=("$dir" "${dirs[@]}")
    [[ -e $dir/.git ]] && { repo=$dir; break; }
    [[ $dir == / ]] && { dirs=("$PWD"); break; }
    dir=$(dirname "$dir")
done

# The project's AGENTS.md (or CLAUDE.md) files, in those.
notes=
for dir in "${dirs[@]}"; do
    file=${dir%/}/AGENTS.md
    [[ -f $file ]] || file=${dir%/}/CLAUDE.md
    [[ -s $file ]] && notes+=$'\n'"# $file"$'\n\n'"$(<"$file")"$'\n'
done

cat <<EOF
Agent harness: ${here%/*}/README.md
That covers self-modification to customize behavior or add features as needed.
\`echo "a task" | $akern\` runs a subagent. It prints its session path first:
\`echo "more" | $akern SESSION\` goes on with it.

Session context: $AKERN_SESSION.d/context.jsonl
That is appended during normal operation - and you can edit directly to prune
and compact (there is no auto-compaction)

Calls in one reply run at the same time. One still running when its \`wait\` runs
out, or when a message arrives, goes on as a job: you are told where its output
goes and how to stop it, and you go on. Its result comes later, as a message,
and wakes you if you have ended your turn. People can write to you at any time;
you read them at your next step.

Before anything hard to undo or seen by others, unless you were asked to do
exactly that, stop and ask: end your turn with the question.

Working directory: $PWD
Git repository: $repo
Date: $(date +%Y-%m-%d)
System: $(uname -sr)
$notes
EOF
