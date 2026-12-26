# show.jq: the event stream as a person reads it: akern.sh's stdout, by show.sh.
# The raw events are in the session file. Run with -nR and $tty (true: color).
# It remembers whether a person types at a terminal (hello says), each call's
# command, to name it again when its result comes, whether a run is open, and
# whether the agent is mid-line, or a prompt is waiting, to end that line
# before anything else. A line that is not JSON is skipped, not fatal.
#
# What a person types, the terminal shows as they type it, so it gets a prompt,
# when a run ends, rather than a label: typed mid-run, it has neither. What is
# piped in, nothing shows, so each send is shown here.
def tag($s; $color): (if $tty then "\u001b[1;\($color)m\($s)\u001b[0m" else $s end) + " ";
def cyan($s): tag($s; 36);
def blue($s): tag($s; 34);
def green($s): tag($s; 32);
def red($s): tag($s; 31);
def yellow($s): tag($s; 33);

# a result's output: its text after the [exit N] line, or of each end, 3 lines or 200
# characters, whichever is less, and the file that has it all.
def output($file):
  (map(select(.type == "text").text) | join("\n") | split("\n")[1:] | join("\n") | rtrimstr("\n"))
  | if . == "" then . else
      (split("\n") as $lines | ($lines[:3] | join("\n")[:200]) as $head | ($lines[-3:] | join("\n")[-200:]) as $tail
       | (length - ($head + $tail | length)) as $more
       | if $more > 1 then [$head, $tail] else [.] end
       | map(gsub("\n"; "\n       "))
       | join("\n" + (yellow("... \($more) more characters in \($file)") | rtrimstr(" ")) + "\n       "))
      | green("output") + . + "\n" end;

def command: (.input.command | strings) // "\(.name) \(.input | tojson)";
def tool: if .input.command then "bash" else .name end;

def prompt: blue("you");

# a send's content as text: a string, or its text blocks, with [type] for others
def said:
  if type == "string" then .
  elif type == "array" then
    map(if type != "object" then empty elif .type == "text" then .text | tostring
        elif .type then "[\(.type)]" else empty end) | join(" ")
  else "" end;

foreach (inputs | fromjson? // empty) as $e ({calls: {}, open: false, bol: true, prompt: false, typing: false, run: false, out: ""};
  .out = ""
  | if $e.type == "text_delta" then
      .out = (if .open then "" else cyan("agent") end) + $e.text
      | .open = true
      | .bol = ($e.text | endswith("\n"))
    else
      (if $e.type == "hello" then .out = green("session") + $e.session + "\n" | .typing = ($e.typing == true)
       elif $e.type == "send" then
         if .typing then .prompt = false # the terminal ended the line, with Enter
         else ($e.content | said) as $s | if $s == "" then . else .out = blue("you") + $s + "\n" end end
       elif $e.type == "thinking" then .out = cyan("thinking") + "\n"
       elif $e.type == "run_start" then .run = true
       elif $e.type == "run_end" then .run = false | if $e.reason != "done" then .out = yellow($e.reason) + "\n" else . end
       elif $e.type == "tool_start" then
         .calls[$e.call] = ($e | command) | .out = green($e | tool) + ($e | command) + "\n"
       elif $e.type == "job" then .out = green("background") + .calls[$e.call] + "\n"
       elif $e.type == "block" then
         ($e.block.status // "done") as $s
         | .out = (if $s == "exit 0" then green($s) else red($s) end)
                  + (.calls[$e.call] // $e.block.name) + "\n"
                  + ($e.block.content | if type == "array" then output($e.output) else "" end)
       elif $e.type == "turn_end" and $e.stop == "end_turn" then
         ($e.usage // {} | add // 0) as $used
         | if $used == 0 then . else
             .out = (cyan("context: \($used)\(if $e.limit then " of \($e.limit)" else "" end) tokens") | rtrimstr(" ")) + "\n" end
       elif $e.type == "turn_end" and $e.stop == "aborted" then .out = yellow("stopped") + "\n"
       elif $e.type == "turn_end" and ($e.stop == "max_tokens" or $e.stop == "refusal") then .out = yellow("stopped") + $e.stop + "\n"
       elif $e.type == "retry" then .out = yellow("waiting") + "\($e.seconds)s, to ask again: \($e.message)\n"
       elif $e.type == "error" then .out = red("error") + $e.message + "\n"
       else . end)
      # the agent's line ends before anything else is shown, and with its turn
      | if .open and (.out != "" or $e.type == "turn_end") then
          .out = (if .bol then "" else "\n" end) + .out | .open = false | .bol = true
        else . end
    end
  # a waiting prompt's line ends before anything else is shown, or at exit
  | if .prompt and (.out != "" or $e.type == "exit") then .out = "\n" + .out | .prompt = false else . end
  # and a new one waits when the kernel starts, when a run ends, and when a
  # command typed between runs is not one
  | if .typing and ($e.type == "hello" or $e.type == "run_end"
        or (.run | not) and $e.type == "error" and $e.where == "command")
    then .out += prompt | .prompt = true else . end;
  .out)
