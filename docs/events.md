# Events

Everything that happens in a session is an event: a JSON object whose first
key is `type`. They travel and are kept one per line, so actors route them by
the start of the line. Every event is written to the bus file, follows it to
`input`, at the head of the pipeline, passes through every actor and then
`tee`, which appends it to the session file and passes it on to `show.jq`,
which renders it as the kernel's stdout (or to `acp.jq`, for `acp.sh`). Unknown
types are ignored by everyone.

## From outside

| Event | Put by | Fields | Effect |
|---|---|---|---|
| `hello` | `input`, first | `session`, `provider`, `model`, `typing` (stdin is a terminal: a person types, and gets a prompt) | shown: the session's path, to resume it |
| `send` | `input` (a typed line), `model` (a turn failed, and the context went back), or a command | `content`: a string, or content blocks (objects with a `type`); `when`: `turn` (default) or `now` | queued in the inbox; with no content, an `error` instead |
| `abort` | a command | `jobs`: `true` also kills jobs, whose results are then dropped | the inbox ends the run: provider stopped (`preempt`), calls killed (`cancel`), what was sent and is still queued handed back |
| `rpc` | a command, from `acp.sh` | `id`, `method`: of a client's JSON-RPC message; the `send` or `abort` it stands for, if any, is the next event it puts | `acp.jq` answers it |
| `eof` | `input`, at the end of stdin | | the kernel exits once nothing is left |
| `exit` | `inbox` when done, or a command | | every actor stops; `input` stops following the bus |
| `error` | `input` for a bad command; `inbox` for a `send` with nothing to send; providers | `where`, `message` | shown |

## Inbox

| Event | Fields | When |
|---|---|---|
| `queued` | `when`, `n` (queue size) | a `send` is queued |
| `preempt` | | a `now` send, or an `abort`, while the model talks |
| `cancel` | `call` | an `abort` finds the call pending (or a job, with `"jobs":true`), or the call is asked for in an aborted run: the tools kill it |
| `returned` | `content`: the blocks of the sends still queued | an `abort` finds sends still queued; jobs' results stay, and go in after |
| `run_start` | `run` | something is delivered while no run is open |
| `message` | `source`: `inbox`, `results` or `results+inbox`; `run`; `message`: a user message | what is due, delivered: an answer for each call first, in call order (for a job, a note saying so and where its output goes), the last ending with `[context: N tokens]`, the sum of the last `turn_end`'s `usage`, if it has one; then queued items (a job's late result is one, as text) |
| `job` | `call` | something is due while the turn's calls still run: each goes on as a job at once (also put by `tools`, below) |
| `continue` | | the model's turn: a user message went in, outside an aborted run |
| `run_end` | `run`; `reason`: `done`, `aborted` or `error` | the model stopped without calls and nothing is due |
| `settled` | | no run, nothing queued, no job |

## Model

| Event | Fields | When |
|---|---|---|
| `system` | `content`: the system prompt | once, after `hello`: what every request of this start of the kernel has |
| `turn_start` | `run`, `turn` | `continue` |
| `retry` | `seconds`, `message` | the server is busy: the provider asks it again after so long |
| `text_delta`, `thinking`, and anything else a provider writes | as the provider writes them | streaming; for display. `thinking`, with no fields: the model starts to think (what it thinks is not shown) |
| `message` | `source: assistant`; `run`, `turn`, `message` | the provider's `result`; `tool_use` blocks kept only when `stop` is `tool_use`; none when it has no content |
| `turn_end` | `run`, `turn`; `stop`: `end_turn`, `tool_use`, `max_tokens`, `refusal`, `aborted`, `error`…; `usage`; `limit` | after the message; `error` when the provider gave no result, or one that does not read |

## Tools

| Event | Fields | When |
|---|---|---|
| `tool_start` | `call`, `pid`, `name`, `input` | for each `tool_use` of an assistant message, once it runs; `pid` is its process group, and is not there if it is not run |
| `job` | `call` | the call still runs when its `wait` runs out |
| `block` | `call`; `output`: the file with all it printed; `block`: its `tool_result`, text `[exit N]`, `[killed]` (stopped by the kernel) or `[not run]` (no such tool, or no command), then the output, plus `name`, `status`, `ran`. Output that is a PNG, JPEG, GIF or WebP image is an `image` block after the text, which names its type and size; of other output that is not text, only its size and file | the call ended |

## Files

| Path | What |
|---|---|
| `S` | the session: every event, deltas included |
| `S.d/bus` | the bus: every event said, as said, this run; what `input` follows |
| `S.d/context.jsonl` | the model actor's context: every message, oldest first, as the model has edited it; made from `S` if it is not there |
| `S.d/context.jsonl.ok`, `.failed` | the context after the last turn that did not fail; and the one that did, put aside |
| `S.d/request.json` | the last request sent to a provider |
| `S.d/calls/ID.out` | a call's stdout and stderr, all of it (in ID, anything but letters, digits, `_` and `-` becomes `_`) |
| `S.d/calls/ID.status`, `.killed`, `.job` | how it ended, whether it was killed, and whether it went on as a job |
| `S.d/claude/` | the `claude` provider's: `state.json` (what its `claude` holds), and a directory for the `claude` it keeps: its stdin (a fifo), stdout (`out`), stderr, pid, and the calls it waits on |

## Providers

A provider is a program: `AKERN_PROVIDER=NAME` runs `akern/providers/NAME.sh`
once per turn. It reads one line on stdin, the request, which the model actor
also keeps in `S.d/request.json`:

| Field | |
|---|---|
| `model` | `AKERN_MODEL`, or `""`: the provider's default |
| `effort` | `AKERN_EFFORT`, or `""`: the provider's default |
| `session` | the session file's path, `S` |
| `system` | the system prompt: what [`akern/system-prompt.sh`](../akern/system-prompt.sh) printed |
| `messages` | the conversation: `{"role":"user"\|"assistant","content":[…]}`, content blocks `text`, `tool_use` (`id`, `name`, `input`) and `tool_result` (`tool_use_id`, `content`, and `name`, `status`, `ran`) |
| `tools` | [akern/tools.json](../akern/tools.json), naming `AKERN_SHELL`: `name`, `description`, `input_schema` |

Every `tool_use` is answered by a `tool_result` in the next user message:
for a call that went on as a job, a note, and its result comes later as text;
for one whose result is not in the context, `[interrupted: …]`. A message may have fields
of other providers: a provider sends its server only what it knows.

It writes events on stdout, one per line: anything to show (`text_delta` with `text`,
`thinking` when the model starts to think, `error` with `where` and `message`, …), which goes onto the bus as it is, and
last, the one that counts:

| Field | |
|---|---|
| `type` | `result` |
| `stop` | `end_turn`, `tool_use`, `max_tokens`, `aborted`, `error`, … |
| `message` | the assistant message: `role`, and `content`, blocks `text` and `tool_use`; and, if it likes, a field named after the provider, with whatever it wants back in later requests |
| `usage` | `input`, `output`, `cache_read`, `cache_write` (tokens) |
| `limit` | the tokens the model's context holds, if it knows |

On `SIGTERM` it stops, and writes its `result` with `stop: aborted` and what it
has so far. A provider that exits without a `result` ends the turn `error`.

A provider runs once per turn, but what it starts need not: `claude`
keeps a `claude` process for the session in `S.d/claude`, and ends it when
the model actor, its parent, is gone. Each turn it checks that the request
goes on from what that `claude` holds, and starts a new one, given the whole
conversation, when it does not.
