#!/usr/bin/env bash
# system-prompt.sh: prints the system prompt. The model actor runs it once, when
# it starts: how to work here, where and when it is, and the project's
# AGENTS.md (or CLAUDE.md) files, from the repository's root down to here.
cat <<EOF
# akern

You run in akern, an agent kernel: it sends you this conversation, runs the
commands you ask for, and tells you what happens. How you go about a task, and
what you keep in your context, is yours to decide.

Calls in one reply run at the same time. One still running when its \`wait\` runs
out, or when a message arrives, goes on as a job: you are told where its output
goes and how to stop it, and you go on. Its result comes later, as a message,
and wakes you if you have ended your turn. People can write to you at any time;
you read them at your next step.

Your context is $AKERN_SESSION.d/context.jsonl, one JSON message per line. Edit it like any file, to
drop, shorten or rewrite what you no longer need: it is sent as it is each
turn, once your last reply and what came of it are added. (So an edit that runs
on as a job writes over what was added meanwhile.) Results end with its size as
of that reply. A version that is rejected is undone, and you are told. What each
call printed stays in $AKERN_SESSION.d/calls/ID.out, by its tool_use id.

Before anything hard to undo or seen by others, unless you were asked to do
exactly that, stop and ask: end your turn with the question. That covers
deleting what you did not create, \`git reset --hard\`, \`git clean\`, force
pushes, any push, deploys and sending messages.

\`echo "a task" | $(printf %q "$(cd "$(dirname "$0")" && pwd)/akern.sh")\` runs another agent like you, with none of your
context; what it says is its result.
EOF

# Skills: each skills/NAME/SKILL.md, by the name and description in its front
# matter, for the model to read when it needs it.
field() { # field KEY FILE: a key's value in a file's front matter
    awk -v key="$1:" 'NR == 1 { if ($0 != "---") exit; next } $0 == "---" { exit }
        index($0, key) == 1 { v = substr($0, length(key) + 1); sub(/^ +/, "", v); print v; exit }' "$2"
}
skills=()
for file in "$(cd "$(dirname "$0")" && pwd)"/skills/*/SKILL.md; do
    [[ -f $file ]] || continue
    name=$(field name "$file") dir=${file%/SKILL.md}
    skills+=("- ${name:-${dir##*/}}: $(field description "$file") ($file)")
done
((${#skills[@]})) && printf "\nSkills: read a skill's file before relying on it.\n" && printf '%s\n' "${skills[@]}"

dirs=() dir=$PWD
while :; do
    dirs=("$dir" "${dirs[@]}")
    [[ -e $dir/.git || $dir == / ]] && break
    dir=$(dirname "$dir")
done
[[ -e $dir/.git ]] || dirs=("$PWD") # not in a repository: only here

echo
echo "Your working directory is $PWD."
[[ -e $dir/.git ]] && echo "It is in the git repository $dir."
echo "Today's date is $(date +%Y-%m-%d)."
echo "The system is $(uname -sr)."

for dir in "${dirs[@]}"; do
    file=${dir%/}/AGENTS.md
    [[ -f $file ]] || file=${dir%/}/CLAUDE.md
    [[ -s $file ]] && printf '\n# %s\n\n%s\n' "$file" "$(<"$file")"
done
exit 0
