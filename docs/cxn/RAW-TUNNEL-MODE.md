# Raw tunnel mode — design (Phase 1, v2)

Status: design, with a working `cxn` client on the design branch. Section
13 lists what is implemented and what is not live yet.
v2 revises v1 to match operator decisions D3 and D4 in the router's
`docs/cxn-router/CREDENTIAL-BROKER-PLAN.md` (branch
`feat/credential-broker`). The headline change is D4: the vendor
runtime runs its own tools on the infer host as an unmodified full
agent, and `cxn` executes no tools in tunnel mode. Client-side tool
hosting and parking (v1 section 5's recommendation) is out, including
as a negotiated option. D3 keeps vendor login out of `cxn`, which only
surfaces login status and errors.

D5 (disabling some runtimes) and D6 (tunnel turns only to a router on the
user's own machine) are withdrawn. The operator chose hosted native
sessions, one sandbox per workspace on infer. Any router reached over
HTTPS may serve a tunnel turn. The router's side is in its
`docs/cxn-router/RUNTIME-MODES.md`, section 4.
This document was written against `cxn v0.2.2` on this branch and a
read-only inspection of the router at
`/home/agi/Projects/constellation-workspace/constellation-router`.
Router paths below are relative to that repository. No router file was
edited and no live provider was called (R7.3).

## 1. Purpose and the compliance line

Raw tunnel mode turns `cxn` from an agent harness into a user interface
and a tunnel in front of a vendor's own runtime:

- `cxn` keeps the same terminal UI and the same ACP server, so a person
  in TUI and a client such as T3 Code see the same experience.
- `cxn` adds no system prompt, tools, policy, turn-context injection, or
  agent loop of its own for a tunneled session.
- `cxn` sends the user's turn, unaltered, to infer (Constellation
  Router, `https://infer.cxn.sh/api/v1`).
- Infer runs the selected provider's native runtime unmodified — Claude
  Code, Codex, Muse, or Google Antigravity's `agy` — and `cxn` relays
  its text, reasoning, tool activity, permission prompts, and usage
  back to the user or ACP client.

The compliance line this design must hold: `cxn` in this mode is a UI
and tunnel in front of the native runtime, not a replacement for it and
not a raw model proxy over the vendor's OAuth tokens. Google's
Antigravity terms, as relayed to this design, permit running the
unmodified harness through supported interfaces, wrapping it with a
third-party UI (for example via ACP), and calling it as a tool or
subagent. They do not permit using its OAuth tokens in third-party
software or repurposing it as a raw model proxy. A tunnel that sends a
user turn to the vendor's own binary through its supported interface
and displays its output sits on the permitted side only if the vendor
binary — not `cxn`, and not a router reimplementation of its wire
protocol — owns the turn. That condition drives several choices below,
in particular tool execution (section 5) and the router contract
(section 8). Note that `internal/antigravity` in the router today is a
wire reimplementation, not the real `agy` binary. That is a known
problem owned by the router thread. This design does not work around
it; it requires the real binary behind the same tunnel contract
(open question 1).

Rules cited below are `RULES.md`. Upstream ownership rules are from
`AGENTS.md`. This feature answers the "Adding a Feature" questions in
`AGENTS.md` as follows: the behavior is owned by
`src/constellation/` (downstream), the typed contract is the tunnel
envelope and event shapes in sections 4 and 8, it needs persistence
(the tunnel binding map in section 7), it needs both text and ACP
output from one snapshot (R5.2), and its end-to-end owner is classified
in section 10.

## 2. How `cxn` talks to infer today

### 2.1 Endpoints and activation

Invoking the binary as `cxn` (or `CXN_MODE` / `CXN_EXCLUSIVE`) selects
the exclusive Constellation provider set
([src/constellation/runtime.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/constellation/runtime.zig:18),
[src/constellation/bundle.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/constellation/bundle.zig:90)).
Every provider slot (`gateway`, `codex`, `grok`) resolves to the same
Constellation bundle, so no upstream provider can leak
([src/constellation/bundle.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/constellation/bundle.zig:87)).
The base URL defaults to `https://infer.cxn.sh/api/v1` and is
overridable only by `CXN_ROUTER_URL`, `CONSTELLATION_ROUTER_URL`, or
`FX_CONSTELLATION_BASE_URL`
([src/constellation/runtime.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/constellation/runtime.zig:78)).
Model discovery is `GET /models` with a disk-cached background sync
([src/constellation/catalog.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/constellation/catalog.zig:98)).
A `x-constellation-capabilities` response header advertises
`signaling-v1` and `refusal-codes-v1`; `cxn` gates body signaling on
that negotiation
([src/constellation/catalog.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/constellation/catalog.zig:266),
[src/constellation/signaling.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/constellation/signaling.zig:76)).

### 2.2 The turn wire protocol

Each model step is one stateless HTTP round-trip:

- `POST {base}/responses`, `accept: text/event-stream`, bearer auth
  from `CXN_API_KEY` or `~/.fx/constellation.json`, or no auth header
  under `FX_AUTH_MODE=host-managed`
  ([src/constellation/transport.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/constellation/transport.zig:437),
  [src/constellation/transport.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/constellation/transport.zig:465)).
- Request headers already identify the client and the conversation:
  `x-constellation-client: cxn`, `x-constellation-client-id: cxn`,
  `session-id`, and `x-constellation-conversation-id`
  ([src/constellation/transport.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/constellation/transport.zig:474)).
  Optional signaling headers (`x-constellation-profile`,
  `x-constellation-phase`, `x-constellation-task-class`,
  `x-constellation-complexity`, `x-constellation-reasoning-need`) are
  added by profile
  ([src/constellation/transport.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/constellation/transport.zig:490)).
- The body is OpenAI Responses API: `model`, `store:false`,
  `stream:true`, `instructions`, `input`, `tools` and `tool_choice`
  when tools exist, `reasoning.effort`, optional
  `max_output_tokens`, and an optional `constellation` signaling
  envelope object
  ([src/constellation/transport.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/constellation/transport.zig:211),
  [src/constellation/signaling.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/constellation/signaling.zig:262)).
- The response is Responses SSE. `cxn` reduces `response.output_text`
  deltas, reasoning deltas, and `function_call` items into its own
  event stream (`content_delta`, `reasoning_delta`, `tool_started`,
  `tool_input_delta`)
  ([src/constellation/transport.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/constellation/transport.zig:716),
  [src/constellation/transport.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/constellation/transport.zig:835)).
  Router decision headers (`x-constellation-route-*`, seat pressure,
  context window, signal acceptance) are captured into
  `RouteTelemetry` and surfaced in ACP `_meta.constellation`
  ([src/constellation/runtime.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/constellation/runtime.zig:396),
  [src/constellation/transport.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/constellation/transport.zig:696)).
- There is no server-side session on this path. `cxn` resends the
  whole projected history on every step, including stored provider
  replay parts (reasoning items) where the provider issued them
  ([src/constellation/transport.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/constellation/transport.zig:101)).
  Tool results are ordinary `function_call_output` items in `input`;
  `cxn` executes the tool locally, appends the result, and sends the
  next request. That loop is the upstream agent orchestrator, not
  `cxn` code.

### 2.3 Where `cxn` (and upstream fx beneath it) injects

Everything in this list is what tunnel mode must suppress. None of it
is optional decoration; each item reaches the model today.

1. **System prompt.** The orchestrator assembles a stable prefix from
   `config.system_prompt` (the fx system prompt,
   [src/builtins/system_prompt.md](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/builtins/system_prompt.md:1),
   "You are fx, a local coding CLI assistant with tool access"),
   `config.custom_tool_guidance`, the skill catalog text,
   `config.host_instructions`, an optional model prompt overlay, and
   static project context (session-start rules, including `AGENTS.md`
   content)
   ([src/core/agent/runtime/orchestrator.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/core/agent/runtime/orchestrator.zig:7416)).
   `buildProviderPrompt` puts that prefix in the `instructions` lane
   and history plus the current user message in the `messages` lane
   ([src/core/agent/runtime/prompt_context.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/core/agent/runtime/prompt_context.zig:228)).
   The Constellation transport joins all instructions with blank
   lines into the Responses `instructions` field, falling back to
   "You are a helpful assistant." when empty
   ([src/constellation/transport.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/constellation/transport.zig:225)).
2. **Turn context.** `buildTurnContextFragment` emits
   `<fx-turn-context>` with workspace root, cwd, OS, shell, date,
   home directory, git branch, worktree state, and GitHub repo
   identity
   ([src/builtins/context.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/builtins/context.zig:2796)).
   A frozen copy rides in instructions on every request; when it
   changes, an `<fx-context-update>` note joins the conversation at
   the step boundary
   ([src/core/agent/runtime/runtime_context.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/core/agent/runtime/runtime_context.zig:1)).
   Scoped rules discovered mid-turn ride on tool results as context
   notes (`carryContextNotes`, D93)
   ([src/core/agent/stream_provider.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/core/agent/stream_provider.zig:286)).
3. **Tools.** Built-in tool specs (shell, read/write/edit/search,
   toolbox, subagents, web search/fetch, and more, in
   [src/builtins/tools.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/builtins/tools.zig:124))
   are projected by mode and serialized to Responses `tools` with
   `tool_choice` and `parallel_tool_calls`
   ([src/constellation/transport.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/constellation/transport.zig:261)).
   MCP and dynamic tools join the same selection.
4. **Skills.** A skill catalog section joins the stable prefix,
   explicitly named skill text rides on the turn's own message, and a
   toolbox menu is injected before the first step
   ([src/core/agent/runtime/orchestrator.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/core/agent/runtime/orchestrator.zig:6756)).
5. **Policy.** Every tool execution passes the permission engine
   ([src/core/permissions/permissions.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/core/permissions/permissions.zig:39),
   R4.1: "Every agent action goes through permissions. No bypass").
   In `auto` mode the Constellation reviewer sends a second model
   request to the same `/responses` endpoint
   ([src/constellation/permission_reviewer.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/constellation/permission_reviewer.zig:19)).
   The system prompt also carries fx safety policy in prose
   (item 1 above).
6. **Agent loop.** The orchestrator owns step limits, compaction,
   recovery and retries, error-handler subturns (refusal recovery,
   fallback judging), subagent spawning, and workspace capture. The
   Constellation error-handler middleware wraps the stream provider
   ([src/constellation/bundle.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/constellation/bundle.zig:79)).
7. **Signaling.** The deterministic analyzer derives phase, task
   class, complexity, and reasoning need from harness message and
   tool state and sends them as headers and/or the
   `constellation` body envelope
   ([src/constellation/signaling.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/constellation/signaling.zig:132)).
   This is harness inference about the turn. Tunnel mode suppresses
   it (section 4), because there is no harness turn to classify and
   because sending it would misrepresent a tunneled turn as a harness
   turn.

## 3. What the router's runtimes do today

This section is the evidence base for the tool-execution decision.
All four runtimes run on the infer host, in router-owned temporary or
seat workspaces — never in the user's workspace.

### 3.1 Claude Code (`internal/clauderuntime`, executor `provider_claude.go`)

Claude Code runs as a real `claude -p` subprocess with stream-json
input/output (`internal/clauderuntime/session.go`, `spawn`). Its own
built-in tools are disabled (`--tools ""`,
`--permission-mode dontAsk`) and a built-in tool call is a hard
failure ("neutralization failed"). Instead, the harness's tool
declarations are exposed to Claude Code over a loopback MCP bridge
(`internal/clauderuntime/mcp.go`, `internal/clauderuntime/tools.go`):
each `tools/call` parks inside the router session until the harness
answers on its next HTTP round-trip. The router returns the parked
calls to the harness as ordinary chat `tool_calls`
(`internal/execute/provider_claude.go`, `claudeToolCalls`), the harness
(`cxn` today) executes them locally, and trailing `role=tool` messages
resume the still-live subprocess (`matchParked`, `deliver` in
`session.go`; `Turn` in `internal/clauderuntime/turn.go`). Parked
sessions expire after 15 minutes. A completed session can be resumed
with `--resume` when the new user-message sequence extends the old one
by exactly one message, matched by content hash under a conversation
`Binding` plus seat and model. The caller's system prompt is never
forwarded; only an environment note (reported cwd/workspace/OS,
parsed by `harnessenv`) is appended
(`internal/clauderuntime/tools.go`, `environmentNote`). History the
SDK session has never seen is flattened into one transcript user
message (`transcript` in `turn.go`).

### 3.2 Codex (`internal/codexruntime`, executor `provider_codex.go`)

Codex runs as an ephemeral `codex app-server` subprocess per turn.
`PrepareInput` (`internal/codexruntime/input.go`) accepts exactly one
stateless text turn: non-empty `tools`, any `tool_choice` other than
`none`, or history with more than one item fail closed with
`codex_runtime_unsupported_input`. The thread starts ephemeral,
`sandbox: read-only`, `approvalPolicy: never`, with the shell tool,
multi-agent, apps, plugins, hooks, browser/computer use, web search,
and analytics all disabled (`internal/codexruntime/client.go`,
`args` and `runProtocol`). A loopback provider guard strips any tools
the SDK tries to send upstream and allows one inference replay. The
caller's `instructions` become Codex `baseInstructions`. Server
requests from the runtime (tool/approval delegation) are refused with
-32601. There is no session continuity across turns: each turn is a
fresh thread in a fresh temp workspace, deleted on return.

### 3.3 Muse (`internal/runtime/muse`, executor `provider_musecode.go`)

Muse runs as one `muse exec --json` subprocess per turn
(`internal/runtime/muse/client.go`, `run`). Its agent tools are
neutralized by flags: `--disable-shell --disable-write
--disable-web-tools`, preset `empty`, `--no-session-log`,
`--disable-request-user-input`, `--max-model-steps 4`, in a throwaway
workspace. The executor flattens the whole conversation into one
prompt string, rendering tool calls and results as text
(`musePrompt` in `internal/execute/provider_musecode.go`). The
runtime descriptor declares `tools` only as an adapted (degraded)
capability: "Tools, including hosted declarations, are adapted to a
text-only turn" (`internal/runtime/muse/runtime.go`). No continuity:
no session log, process exits per turn.

### 3.4 Antigravity (`internal/antigravity`, executor `provider_antigravity.go`)

Today this is a wire reimplementation against Cloud Code HTTP
endpoints, not the `agy` binary. Caller tools are translated to
function declarations and tool calls return to the harness
(`internal/antigravity/translate.go`); with no tools attached it
injects a "tools unavailable" rule into the native prompt
(`internal/antigravity/native.go`). Per the brief, this is a known
problem the router thread owns. Tunnel mode must not be designed
around it: the contract in section 8 applies to the real `agy` binary
when it lands, and until then Antigravity is simply unavailable in
tunnel mode (open question 1).

### 3.5 Summary

| Runtime | Native binary? | Native tools today | Who executes tools today | Session across turns |
|---|---|---|---|---|
| Claude Code | Yes (`claude -p`) | Disabled; harness tools via MCP park | Harness (`cxn`) locally | Live parked process; `--resume` by hash prefix |
| Codex | Yes (`codex app-server`) | Disabled; non-empty tools rejected | Nobody | None; ephemeral per turn |
| Muse | Yes (`muse exec`) | Disabled by flags | Nobody | None; no session log |
| Antigravity | No (wire reimplementation) | Translated declarations | Harness locally | Sent history each turn |

Two facts follow for the tunnel design. First, none of the four
runtimes today runs as an unmodified full agent with its own tools on
behalf of a harness client: Claude parks harness tools, Codex and
Muse disable tools, and Antigravity is a wire reimplementation.
Second, enabling any of them as a full agent is router-side work on
the pinned vendor binary. D4 settles the direction — Claude first
as a full agent, then Codex, then Muse, then `agy` — and section 5
records what `cxn` sends and relays given that direction.

## 4. The proposed mode

### 4.1 Selection

Tunnel mode is a per-session property, orthogonal to harness profile
and permission mode. One concept, one name on every surface (R5.1,
following the `fx-cli-shape` skill):

- CLI flag: `cxn --tunnel <runtime>` for interactive and one-shot
  runs; `cxn acp --tunnel <runtime>` for the ACP server.
- Environment: `CXN_TUNNEL=<runtime>` (context carrier for T3 Code
  and scripts, the role env vars already play for `CXN_PROFILE`).
- Setting: `tunnel` in `~/.fx/settings.json` (profile-owned, never in
  project `.fx.json`, because selecting a runtime is a trust decision
  like provider selection).
- ACP: a `tunnel` config option advertised in `configOptions`
  alongside the existing profile/effort options, settable via
  `session/set_config_option`. T3 Code model picking stays the model
  surface; the tunnel option selects which native runtime serves it.
- TUI: `/tunnel <runtime|off>` slash command, switching between
  turns of the same session (section 7).

Values are `off` (default, today's harness behavior), a runtime id from
the router's catalog such as `claude-code`, that id's family (`claude`),
or `auto` for every runtime the router offers. `cxn` has no list of
runtimes or tunnel models of its own: each model's `tunnel` and `runtime`
fields decide. Workflow aliases such as `constellation/auto` are rejected
as tunnel models (settled, former open question 9), and
Antigravity is omitted until the router runs the real `agy` binary
(settled, former open question 1). Runtime rollout
order is Claude Code first (its real binary is already in the router
image), then Codex via `codex app-server`, then Muse, then `agy`.
`cxn` offers only runtimes the connected router advertises for
tunnel mode in its `/models` capabilities (section 8.1); a runtime
the router does not advertise is not offered.
Precedence follows the established chain: flag > env > setting >
built-in default `off`. A tunnel/model combination the router does
not offer fails with a clear error naming both values; it never
silently falls back to harness mode, because a silent fallback would
inject an fx system prompt the user explicitly turned off. The
selected runtime must also appear in the `/models` catalog offers;
startup makes no network call to check this (R2.2) — the check
happens lazily from the already-fetched catalog, and definitively at
first turn.

Invoking the binary as `cxn` remains the gate for any Constellation
behavior, tunnel included. Bare `fx` never tunnels.

### 4.1a Before the first turn

`cxn` checks two things before it sends a tunnel turn:

1. **Transport.** The router URL is `https://`, or plain `http://` to
   this machine (`localhost`, `127.0.0.1`, `::1`). A URL with user
   information in it is refused.
2. **Capability.** The router advertises `raw-tunnel-v1` in
   `x-constellation-capabilities` on `/models`.

If either fails, `cxn` says why and sends nothing.

The runtime's tools run where the router hosts the native session. With a
hosted router that is the workspace's sandbox, not the directory `cxn` was
started in. `cxn` does not sync files between the two.

Vendor login runs outside `cxn`, through the router and web app. `cxn`
shows the login status the router reports (`login_required`, section 8.6)
and never prompts for or relays vendor credentials.

### 4.2 What goes on the wire per turn

Tunnel mode reuses `POST /responses` and the existing Responses SSE
reduction path (section 8 argues why not a new endpoint), with these
differences, serialized by a new downstream transport
(`src/constellation/tunnel.zig`, section 9):

- `instructions`: absent. Not empty-string-with-fallback: the
  tunnel serializer never writes the field, and never writes
  "You are a helpful assistant.".
- `input`: exactly the user's turn, unaltered — the raw text and
  attachments as submitted. No projected history, no context notes,
  no steering frames, no tool results (D4: tools are the runtime's).
  On a runtime switch, the bounded handoff payload of section 7 is
  added as a separate, clearly delimited item (never merged into the
  user's text). When answering a permission/question checkpoint,
  `input` is empty and the answer rides in the envelope instead
  (section 8.4).
- `tools` / `tool_choice`: absent, always. Under D4 the runtime
  brings its own tools; `cxn` sends no schemas in tunnel mode under
  any configuration. Muse is text-only until the router advertises
  otherwise (section 5.1), which under D4 means the router runs it
  with its own tools enabled — the change is router-side.
- `model`: the selected model, normalized as today
  (`gateway:`/`constellation:`/`cxn:` prefixes stripped,
  [src/constellation/runtime.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/constellation/runtime.zig:354)).
  `constellation/auto|smart|efficient` workflow aliases are rejected
  in tunnel mode with an explicit error: an alias is a harness
  routing instruction, and a tunnel turn has no harness to route.
  The user must name a concrete model or a concrete runtime.
- `reasoning.effort`: forwarded when the user selected an effort,
  because effort is a user choice, not harness inference. Profile
  fixed-effort policy is not applied.
- Tunnel envelope (new `constellation` body object fields, section 8):
  `mode: "raw_tunnel"`, `runtime`, `tunnel_session_id`,
  `client_turn_id`, and on switch
  `handoff: "resume"|"transcript"|"fresh"`. When the previous stream
  ended at a permission/question checkpoint, the envelope instead
  carries `checkpoint_answer` (section 8.4) and `input` is empty.
- Headers: the existing client/conversation headers, plus
  `x-constellation-tunnel: <runtime>`. No signaling headers, no
  body signaling envelope from the analyzer.

### 4.3 What is suppressed

Suppressed means the code path that would build it does not run for
a tunneled turn — not that its output is built and then dropped:

- fx system prompt, custom tool guidance, model prompt overlay,
  host instructions, static project context (`AGENTS.md` session
  rules), skill catalog and explicit skill text, toolbox menu.
- `<fx-turn-context>` and `<fx-context-update>` entirely, with no
  environment-note exception: under D4 the runtime runs in the
  appliance workspace and builds its own environment context from
  its own cwd config there. `cxn` sends no cwd/workspace/OS labels
  in tunnel mode.
- Scoped-rules context notes and all carried-tag escaping.
- fx tool specs, MCP tool hosting, dynamic tools, subagents,
  `ask_user_question`, web search/fetch as `cxn` tools.
- The agent loop beyond one HTTP round-trip per turn or checkpoint
  answer: no compaction, no recovery retries that alter the turn, no
  error-handler model subturns, and no workspace capture (settled:
  the runtime's tool events are the display record, section 11).
- The `auto`-mode permission reviewer model call as a silent
  pre-check. Permissions in tunnel mode are specified in section 6.
- Profile signaling (headers and body envelope) and profile effort
  policy.

### 4.4 What `cxn` still does

Kept, because it is the UI half of the tunnel: TUI transcript
rendering, ACP `session/update` notifications (message, reasoning,
tool-call, and usage chunks mapped from tunnel events), session
persistence of the tunnel transcript and binding map (section 7),
cancellation (cancel flag closes the HTTP request; the router maps
client disconnect to runtime cancel, R2.4), auth and catalog as
today, route telemetry display, and relay of the runtime's tool
activity, permission prompts, and questions with the user's answers
sent back (sections 5 and 6). `cxn` executes no tools in tunnel mode
(D4), including shell commands the runtime requests.

## 5. Tool execution: runtime-side only (D4)

Decision D4 reverses v1 section 5. The vendor runtime runs its own
tools on the infer host as an unmodified full agent. `cxn` executes
NO tools in tunnel mode. Client-side tool hosting and parking is
out, including as a negotiated option. The router's current Claude
pattern (built-in tools off, harness tools parked over MCP,
section 3.1) is what the router moves away from for this mode; it
remains the pattern for non-tunnel harness traffic until the router
retires or retains it separately.

Consequences, stated once:

- The runtime decides, executes, and observes its own tool results
  inside its own loop. There is no checkpoint per tool batch and no
  tool result ever travels from `cxn` to the router on the tool path.
- `cxn` receives tool *activity* (start, output, end) as display
  events and renders it in the existing transcript and ACP
  tool-call updates (section 8.3). Displayed output is terminal-safe
  text (R4.6), never re-executed, never fed back as prompt content.
- Tools act on the host of the native session (section 4.1a), not in
  `cxn`'s working directory.
- The compliance story strengthens under D4. The binary, its system
  prompt, its tools, and its permission policy are entirely
  vendor-owned; `cxn` is a UI in front of a supported interface.
  Nothing in tunnel mode constructs a vendor wire request, holds a
  vendor credential, or presents a vendor client identity.

### 5.1 What changes router-side (not `cxn` work)

- Claude Code: run as a full agent with its own built-in tools
  enabled in the appliance workspace (today: `--tools ""`,
  `--permission-mode dontAsk`, MCP-parked harness tools). Its
  permission prompts and questions must be surfaced to the router
  as checkpoint events (section 8.4) instead of auto-answered.
- Codex: sessionful `codex app-server` threads per binding with the
  runtime's own tools in the appliance workspace (today: ephemeral,
  tools stripped, server requests refused, section 3.2). Rollout
  after Claude.
- Muse: run with its own tools enabled (today: shell/write/web
  disabled, preset `empty`, `--no-session-log`, section 3.3). Treat
  Muse as text-only in `cxn`'s picker until the router advertises
  tunnel tool support for it; the enabling change is router-side.
- `agy`: omitted until the router adds the real binary.

### 5.2 Checkpoints are for humans, not tools

The only mid-turn stops are the runtime's own permission prompts
and user questions. At a checkpoint the router ends the SSE stream
with a `constellation.checkpoint` event naming the outstanding
prompt; `cxn` shows it through the existing TUI/ACP surfaces; the
user's answer returns on the next request as `checkpoint_answer`
(section 8.4); the router delivers it to the live native session
and streams the continuation. Tool calls themselves never
checkpoint.

## 6. Permissions and questions: relay only

There is exactly one permission domain in tunnel mode: the native
runtime's own policy, executing on the appliance. `cxn`'s permission
engine (R4.1) governs actions `cxn` itself takes; in tunnel mode
`cxn` takes no tool actions, so the engine is not consulted for
runtime tools and no `cxn` approval is fabricated, cached, or sent
as a blanket pre-approval. (Former open question 5, settled here:)

- **Permission prompt.** Runtime asks → router emits
  `constellation.permission_request` followed by
  `constellation.checkpoint` → `cxn` renders the existing approval
  surface (TUI approval prompt; ACP `session/request_permission`
  over the existing path in
  `src/acp/jsonrpc.zig`) labelled as a runtime permission request
  for the named runtime, showing tool name, arguments summary, and
  targets exactly as the router supplies them → user allow/deny →
  next request carries `checkpoint_answer`
  `{checkpoint_id, kind: "permission", decision: "allow"|"deny"}` →
  router forwards the decision to the live runtime session. A deny
  is delivered to the runtime as its own refusal outcome; the
  runtime decides what to do next. `cxn` never converts a deny into
  a locally executed alternative.
- **Auto mode.** The session permission mode still exists in tunnel
  mode, but in `auto` a runtime permission prompt is still shown to
  the user in v1. Rationale: the `auto` reviewer is a `cxn` model
  judging `cxn` actions; silently answering a vendor runtime's
  prompts with a second model call would put `cxn` policy inside
  the vendor loop and blur the D4 line. Revisit only with an
  explicit operator decision. `full-access` likewise does not
  auto-answer runtime prompts in v1; the checkpoint is always
  shown. This is deliberately more conservative than harness mode.
- **User question.** Same checkpoint mechanics with
  `kind: "question"`: router emits
  `constellation.user_question` + checkpoint; `cxn` renders it
  through the existing question surface (TUI question prompt; ACP
  client question flow where the client supports it, otherwise the
  TUI prompt); the answer returns as
  `{checkpoint_id, kind: "question", answer: <string>}` or
  `{..., selected: [<id>]}` for choice questions. Free text is
  forwarded verbatim; `cxn` adds no framing.
- **Timeouts and cancel.** A checkpoint the user never answers ends
  when the router expires the native session prompt (router-side
  timeout, surfaced as a `notice`); `cxn` shows the expiry and the
  turn state, never retries the prompt silently (R3.3). User cancel
  closes the HTTP request; the router cancels the native turn
  (R2.4). Any action the runtime already took on the appliance
  before cancel stands; the transcript must say so via the final
  `notice`/tool events rather than implying nothing happened.

Login errors follow the same relay rule (D3): a `login_required`
error from the router (section 8.6) renders the router's message
and the appliance login path (web app), and `cxn` offers no login
prompt of its own in tunnel mode.

## 7. Session identity, resume, and model/runtime switch

### 7.1 Identity

- `tunnel_session_id`: generated by `cxn` once per tunnel session
  (UUID), stable across turns, switches, and `cxn` restarts within
  the session. This is the only tunnel identity `cxn` invents.
- Binding: `(tunnel_session_id, runtime, model)`. Router-side, the
  binding additionally pins seat and the native session; `cxn`
  never chooses a seat and treats `runtime_session_id` (returned by
  the router in checkpoint/completed events) as opaque.
- `client_turn_id`: generated by `cxn` per user turn (UUID), echoed
  by the router in every event of that turn for correlation and
  idempotent retry detection (section 8.5).

### 7.2 What each side holds

`cxn` holds, persisted in a downstream-owned sidecar (section 9,
former open question 12 settled): the active selection
`{runtime, model}`, the bindings map
`"<runtime>:<model>" → {runtime_session_id?, state:
live|completed|unknown}`, the display transcript (user turns
verbatim, assistant text, reasoning as displayed, tool activity,
permission/question outcomes, notices, usage totals), and the id of the
turn that opened the last checkpoint. Only that turn may answer it, so the
id lets `cxn` show and answer the prompt after a restart (section 8.6).

The router holds the live native session per binding: the vendor
process/thread, its native memory, its seat and credential digest,
and any outstanding runtime-side prompt behind a checkpoint. Native
continuity lives there, not in resent history. `cxn` sends history
only as an explicit switch handoff (section 7.3).

### 7.3 Resume and switch semantics

Resume is the default: a turn whose `(runtime, model)` matches an
existing live binding continues that native session; `cxn` sends
only the new user turn. Switches happen only between turns and
never with a checkpoint outstanding (answer or cancel it first):

- **`handoff: "resume"`** — target binding exists router-side.
  `cxn` sends no transcript. Continuity is whatever the runtime
  kept. Used when switching back to a runtime/model used earlier.
- **`handoff: "transcript"`** — first turn on a new runtime/model.
  `cxn` renders a bounded handoff transcript (former open question
  7, settled: no approval step in v1) and shows a one-line notice
  in the transcript before sending: "Switching to <runtime>;
  sending a <N>-turn handoff transcript." Rendering: neutral
  `user:` / `assistant:` text lines from the display transcript,
  most recent turns first within a fixed byte budget (initial
  budget: 64 KiB, newest turns kept, older turns dropped), tool
  activity summarised as one line per call
  (`[tool <name> completed]`), no reasoning text, no raw tool
  output. The router seeds the fresh native session with it through
  the runtime's supported session-start surface (for Claude Code:
  as the first user message of a new session, mirroring today's
  `transcript()` fallback in `internal/clauderuntime/turn.go`) —
  never by forging native history. The user's new turn follows as
  its own unaltered `input` item.
- **`handoff: "fresh"`** — only on explicit user request
  (`/tunnel <runtime> --fresh` if adopted in implementation). No
  transcript sent; the notice still shows.

Router restart or binding expiry: the router returns
`session_expired` (409, section 8.6). `cxn` then retries that same
turn exactly once with `handoff: "transcript"` naming the same
`client_turn_id` (so the router can deduplicate), and shows a
notice that the native session was lost and reseeded. It never
replays a turn whose outcome is unknown beyond that one reseeded
retry (R3.3), and never falls back to harness mode.

### 7.4 What is lost on switch

Native memory, compaction state, prompt cache, and reasoning replay
do not transfer; only the bounded text transcript transfers, and
only in `transcript` mode. Tool activity on the appliance stands
(files edited remotely stay edited); switching runtime does not
undo, move, or re-execute anything. Usage display resets per
binding while `cxn` keeps session totals. These losses are stated
in the switch notice, not buried.


## 8. Router contract (implementable spec)

Normative for the router engineer. "Vendor program" means the real
vendor binary (Claude Code `claude`, Codex `codex app-server`, Muse
`muse`, future `agy`). Requirements use MUST/SHOULD in the RFC 2119
sense, inside code spans where the exact token matters.

### 8.1 Capability negotiation

- `GET /models` MUST include header
  `x-constellation-capabilities: signaling-v1, raw-tunnel-v1`
  (tokens comma-separated; `raw-tunnel-v1` present only under the
  when the router can host native sessions). Existing tokens unchanged.
- Each tunnel-capable catalog entry in the `/models` JSON body MUST
  carry additive fields: `runtime` (one of `claude-code`, `codex`,
  `muse-code`), `tunnel: true`, and `image_input` (one of
  `native`, `text_only`, `rejected`; section 11, question 8). Offers
  the router cannot host MUST NOT carry `tunnel: true`.
- `cxn` MUST refuse tunnel mode when `raw-tunnel-v1` is absent,
  with the section 4.1a message, before sending any tunnel request.

### 8.2 Endpoints

Exactly two endpoints participate. No new endpoint is introduced.

1. `POST /responses` — one user turn, one switch-seeded turn, or
   one checkpoint answer (section 8.4). Response is SSE
   (`text/event-stream`) for turn/answer requests. This reuses
   auth, admission, seat leasing, billing, deadlines, and cancel
   plumbing already on this route.
2. `GET /models` — negotiation only (section 8.1), as today.

All other public routes MUST reject tunnel envelopes. A tunnel
envelope on a non-`/responses` route is `invalid_tunnel_request`.

### 8.3 Request shape

Headers: existing `Authorization` (bearer or host-managed absence),
`x-constellation-client: cxn`, `session-id`,
`x-constellation-conversation-id`, plus
`x-constellation-tunnel: <runtime>`.

Body (Responses shape, restricted):

```json
{
  "model": "<concrete model id, never a constellation/* alias>",
  "store": false,
  "stream": true,
  "input": [ { "role": "user", "content": "<user turn, verbatim>" } ],
  "constellation": {
    "mode": "raw_tunnel",
    "runtime": "claude-code",
    "tunnel_session_id": "<uuid>",
    "client_turn_id": "<uuid>",
    "handoff": "resume"
  }
}
```

Field rules (violations are `invalid_tunnel_request`, HTTP 400,
section 8.6; fail closed, never silently drop or rewrite):

- `constellation.mode` MUST be `raw_tunnel`. `runtime` MUST equal
  the header value and MUST be an advertised tunnel runtime for
  `model`.
- `instructions` MUST be absent. Present instructions are rejected,
  not dropped.
- `tools`, `tool_choice`, `parallel_tool_calls` MUST be absent.
- `input` MUST be exactly one of:
  (a) one user item (the turn);
  (b) one user item preceded by one handoff item
  `{ "role": "user", "handoff_transcript": "<bounded text>" }`
  (only when `handoff` is `transcript`; text capped router-side at
  128 KiB, excess rejected, not truncated);
  (c) empty (`[]`) when `checkpoint_answer` is present.
  Images are not supported by the native agent yet; `cxn` says so and
  sends the text only.
- `reasoning.effort` MAY be present when the user selected an
  effort; the router forwards it to the runtime's supported knob or
  ignores it if the runtime has none. Unknown effort values are
  ignored, not rejected.
- No other top-level field is allowed. The native agent rejects unknown
  fields, including `max_output_tokens`, and accepts only string content.
- Checkpoint-answer requests MUST carry
  `"checkpoint_answer": {"checkpoint_id": "<id>", "kind":
  "permission"|"question", ...}` inside `constellation` (section 8.4),
  with an empty `input`. `cxn` still sends `handoff` on an answer, and
  the router ignores it.
- Size caps: total body bounded by the existing public request cap;
  `handoff_transcript` additionally capped as above. Over-cap is
  `invalid_tunnel_request`.

### 8.4 SSE events

Framing is standard SSE (`event:` + `data:` JSON lines), one event
per frame. Every tunnel event's `data` MUST contain:
`seq` (per-turn monotonic integer starting at 0), `tunnel_session_id`,
`runtime_session_id` (once the router has bound a native session;
`null` before), `client_turn_id`, and `runtime`. Text and reasoning
MAY ALSO be emitted as stock Responses events
(`response.output_text.delta`, reasoning deltas) for compatibility;
if both forms are emitted they MUST carry identical text. `cxn`'s
reducer consumes the tunnel events below and ignores unknown event
types. Exactly one terminal event (`constellation.completed`,
`constellation.checkpoint`, or `constellation.failed`) closes each
stream; the router MUST close the HTTP body after it.

| Event | Data fields (beyond common) | Meaning |
|---|---|---|
| `constellation.notice` | `kind`: `queued` (with `position`: int)\|`session_started`\|`session_resumed`\|`handoff_applied`\|`session_reseeded`\|`login_status`; `text`: string | Informational; render in transcript, never prompt content. `queued` means the turn waits for capacity; `cxn` shows "Waiting for capacity, position N". `login_status` text carries the D3 status from the appliance login flow. |
| `constellation.text_delta` | `delta`: string | Assistant text chunk. |
| `constellation.reasoning_delta` | `delta`: string | Reasoning chunk as the runtime exposes it; empty where the runtime exposes none. |
| `constellation.tool_start` | `tool`: {`id`, `name`, `kind`: `shell`\|`read`\|`write`\|`search`\|`web`\|`subagent`\|`other`, `summary`: string, `parent_tool_id`: string\|null} | Runtime began a tool call on the appliance. `summary` is a short human label (command or path), not full arguments. |
| `constellation.tool_output` | `tool_id`: string, `delta`: string, `stream`: `stdout`\|`stderr`\|`progress` | Incremental tool output. Bounded per event by router cap; `cxn` caps retained display per R3.7. |
| `constellation.tool_end` | `tool_id`: string, `status`: `success`\|`error`\|`cancelled`, `summary`: string | Tool finished. `summary` short; full output already streamed via `tool_output`. |
| `constellation.subagent_start` | `subagent`: {`id`, `label`: string, `parent_tool_id`: string\|null} | Runtime spawned a subagent. Pair with `tool_start` kind `subagent` bearing the same id; `cxn` shows the pair once. |
| `constellation.subagent_end` | `subagent_id`: string, `status`: `success`\|`error`\|`cancelled`, `summary`: string | Subagent finished. |
| `constellation.permission_request` | `permission`: {`id` (= checkpoint id), `tool_name`, `summary`, `targets`: [string]} | Runtime asks permission. Always followed by `constellation.checkpoint`. |
| `constellation.user_question` | `question`: {`id` (= checkpoint id), `prompt`: string, `options`: [{`id`, `label`}] \| null} | Runtime asks the user. `options: null` means free text. Always followed by checkpoint. |
| `constellation.checkpoint` | `checkpoint`: {`id`, `kind`: `permission`\|`question`} | Terminal for this stream. Native session stays live awaiting the answer. |
| `constellation.usage` | `usage`: {`input_tokens`: int\|null, `output_tokens`: int\|null, `reasoning_tokens`: int\|null, `cached_input_tokens`: int\|null} | Emitted once before terminal event when the runtime reports usage; nulls where unknown. Never fabricated. |
| `constellation.completed` | `runtime_session_id`: string, `binding_state`: `live`\|`completed` | Turn finished normally. |
| `constellation.failed` | `error`: {`code`, `message`, `retryable`: bool} | Turn failed; codes in section 8.6. Stable codes only, no provider internals (existing router discipline). |

Answer round-trip: the next `POST /responses` for the same binding
MUST carry `checkpoint_answer`, inside the `constellation` object, before
any new user turn:

```json
"checkpoint_answer": {
  "checkpoint_id": "<id from checkpoint event>",
  "kind": "permission",
  "decision": "allow"
}
```
```json
"checkpoint_answer": {
  "checkpoint_id": "<id>",
  "kind": "question",
  "answer": "<free text verbatim>"
}
```
```json
"checkpoint_answer": {
  "checkpoint_id": "<id>",
  "kind": "question",
  "selected": ["<option id>", ...]
}
```

```json
"checkpoint_answer": {
  "checkpoint_id": "<id>",
  "kind": "question",
  "decision": "deny"
}
```

A question with `options` is answered with `selected`, and one whose
`options` is null with `answer`. `decision: "deny"` declines a question.
Several questions arrive as consecutive checkpoints. When the user cancels
the turn at a prompt, or cancels or loses the connection while an answer is
being delivered, `cxn` sends `decision: "deny"` and disconnects. It waits up
to 2 seconds for each of connecting and the response. If the denial cannot be
delivered, the next turn gets `checkpoint_outstanding` and recovers as in
section 8.6. A free-text answer over 64 KiB is declined with a notice.

A permission prompt shows the whole `summary` and every `targets` entry.
Control characters and invisible characters are made visible. A request too
long to show whole is denied with a notice; it is never cut and then offered.

Router rules: an answer naming an unknown/finished checkpoint is
`unknown_checkpoint` (400). A new user turn while a checkpoint is
outstanding is `checkpoint_outstanding` (409). A valid answer
resumes the same native session and the response streams the
continuation under the *original* `client_turn_id`; the answer
request's own `client_turn_id` MUST equal the original turn's (part
of the envelope echo), else `invalid_tunnel_request`. Answers are
delivered to the runtime verbatim; the router adds no framing text
of its own inside the vendor protocol beyond what that protocol
requires to encode the answer.

### 8.5 Session identity, resume, switch (router side)

- Binding key: `(tunnel_session_id, runtime, model)` plus the
  leased seat. One live native session per binding; a second live
  turn on the same binding while one is in flight is rejected
  `checkpoint_outstanding` if a checkpoint is open, else
  `invalid_tunnel_request` (concurrent turn).
- `handoff: "resume"` with no live/completed native session for
  the binding: if a completed native session is resumable through
  the runtime's own resume surface, resume it (emit
  `session_resumed`); otherwise `session_expired` (409).
- `handoff: "transcript"`: start a fresh native session, seed it
  with `handoff_transcript` as first context through the runtime's
  supported session-start surface, emit `handoff_applied`, then run
  the user turn in that session. Idempotency: a repeated request
  with the same `tunnel_session_id` + `client_turn_id` whose
  original already seeded a session MUST NOT seed twice; return
  `session_expired`-free continuation or the recorded outcome.
- `handoff: "fresh"`: start a fresh native session, seed nothing.
- Client disconnect mid-stream: cancel the native turn, keep the
  binding's native session state as the runtime leaves it, emit
  nothing further (no client). A later turn on the binding follows
  the resume rules above; `cxn` shows the cancellation locally.
- The router MUST NOT forward `checkpoint_answer`, handoff text, or
  notices into any later non-tunnel request, and MUST NOT leak
  tunnel session state across tunnel sessions or seats.

### 8.6 Error and refusal codes

Errors before streaming: HTTP status + JSON body
`{"error": {"code": "<code>", "message": "<text>"}}`. Errors
mid-stream: `constellation.failed` with the same code/message.
`message` is display text for `cxn` to show verbatim (terminal-safe
per R4.6 at render); `code` is the stable machine token.

| Code | HTTP | Retryable | Meaning / `cxn` behaviour |
|---|---|---|---|
| `capacity_exhausted` | 429 | yes | No room for another native session. `cxn` says so and the user may retry; it never retries on its own. |
| `queue_timeout` | 503 | yes | The turn waited too long for capacity. Same handling as `capacity_exhausted`. |
| `runtime_mismatch` | 400 | yes | The router rejected the requested runtime for this model. `cxn` reports the refusal and refreshes the catalog on the next prompt. It never resends the message or approval automatically. A pinned runtime stays pinned. |
| `login_required` | 401 | no | No usable vendor login on the appliance (D3). `cxn` shows the router message and points to the web-app login flow; offers no credential prompt. |
| `session_expired` | 409 | yes, once | Binding's native session is gone (restart/expiry). `cxn` retries once with `handoff: "transcript"` (section 7.3). |
| `checkpoint_outstanding` | 409 | no | New turn attempted while a permission/question checkpoint is open. The body carries that checkpoint and its permission or question. `cxn` shows it again, answers it under the turn id it saved, lets that turn finish, then sends the new message. Without a saved turn id, or when the answer is rejected, it says the prompt was not approved and reseeds with `handoff: "transcript"`. |
| `unknown_checkpoint` | 400 | no | Answer names no open checkpoint. `cxn` shows the failure; the turn is ended visibly. |
| `invalid_tunnel_request` | 400 | no | Envelope/field violation (section 8.3), alias model, instructions/tools present, oversize handoff. `cxn` shows code + message; this is a client bug, never auto-retried. |
| `runtime_unavailable` | 502 | yes | Vendor binary missing/crashed on the appliance, or native session launch failed before output. `cxn` may offer manual retry; never auto-retries a turn that produced output. |
| `runtime_failed` | 502 | no | Native turn failed after starting. Any `tool_*` events already emitted stand as history. |
| `refusal` | 200 (streamed) | no | The runtime itself refused the turn (content refusal by the vendor model). Delivered as streamed text/`runtime_failed`-free completion where the runtime expresses it as text; where the runtime errors with a refusal class, map to this code. `cxn` shows it as the runtime's answer, no error-handler subturns. |

### 8.7 Trust boundaries

`tunnel_session_id`, `client_turn_id`, checkpoint ids, and handoff
text are untrusted client input: bound sizes, treat ids as opaque,
never parse paths out of handoff text into filesystem access.
Vendor credentials remain appliance seat secrets injected into the
vendor process by the router (D3); they never appear in tunnel
events, errors, or usage. `cxn` MUST NOT send vendor credentials,
and the router MUST NOT accept any from the client on tunnel
requests.


## 9. Fork discipline and implementation plan

All new logic lives under `src/constellation/` (excluded from the
upstream patch-surface count). Baseline today is **30 upstream-owned
files** (`scripts/patch-surface.sh`; warn 12 already exceeded, fail
50). Upstream files are touched only at existing downstream hook
points, labelled `downstream-hook` in each PR description. Steps
are PR-sized and independently mergeable; each step lists its own
patch-surface delta (cumulative worst case: 30 → 31).

**Step 1 — Selection, transport check, capability negotiation.**
New `src/constellation/tunnel.zig` (selection resolution:
`--tunnel <runtime>` / `CXN_TUNNEL` / `tunnel` setting; alias and `auto` rejection; both section 4.1a
refusal messages).
Register the flag in `src/main.zig` parsing (pattern of `--profile`,
already counted: +0) and optionally `scripts/cli_shape_registry.json`
(already counted: +0) per R5.1. Catalog: record `raw-tunnel-v1` and
per-offer `runtime`/`image_input` in
`src/constellation/catalog.zig` (downstream: +0). Tests: precedence,
refusals. Delta: **+0 files.**

**Step 2 — Tunnel serializer and SSE reducer (text path).**
New `src/constellation/tunnel_transport.zig`: section 8.3 request
building (no instructions/tools ever), section 8.4 event reduction
for `text_delta`, `reasoning_delta`, `notice`, `usage`,
`completed`, `failed`, mapped onto the existing stream-provider
event sink. Fuzz target for the event parser (R3.2;
`tests/fuzz/targets.json` — verify counted status at implementation
time; worst case +1, see step 5). Delta: **+0 (worst +1).**

**Step 3 — Session sidecar, resume, and switch handoff.**
Downstream-owned `~/.fx/tunnel-sessions/<sha256>.json` (former question
12, settled: no `session_codec.zig` change): selection, bindings
map, display transcript needed for handoff
rendering. Written via temp-file + atomic rename (R3.4), versioned
(`{"version": 1, ...}`, unreadable-newer opened read-only per
R3.5). Handoff renderer (64 KiB budget, section 7.3) and the
once-only `session_expired` reseed retry live in `tunnel.zig`.
Delta: **+0 files** (all downstream).

**Step 4 — Checkpoint relay (permission and question).**
`tunnel_transport.zig` reduction for `permission_request`,
`user_question`, `checkpoint`; answer building per section 8.4.
Rendering reuses the existing TUI approval/question surfaces; ACP
wire reuse touches `src/acp/server.zig` / `src/acp/prompt.zig`
(already counted: +0) for `session/request_permission` and the
question flow in relay form. The `tunnel` config option is added
to `configOptions` and `session/set_config_option` here as well.
Delta: **+0 files.**

**Step 5 — Tool and subagent activity rendering.**
Reduction for `tool_start`/`tool_output`/`tool_end`,
`subagent_start`/`subagent_end` into transcript blocks and ACP
tool-call updates. Preferred routing is through already-counted ACP
files (+0); if `src/acp/tool_call_presentation.zig` must change, it
is currently uncounted: **+1 file** (cumulative worst case 31).
`/tunnel` slash command spec in `src/builtins/commands.zig`
(counted: +0) lands in this or step 1.

**Step 6 — E2E against a fake appliance router.**
New `tests/e2e/cxn-raw-tunnel.test.ts` (downstream-owned) with
scripted SSE covering sections 10.2–10.5; PGSO classification
(intentional exclusion) in `scripts/pgso/corpus.json` and
`scripts/pgso/tests/test_corpus.py` (both already counted: +0)
plus shard weight in `tests/e2e/ci-shard-weights.json` (counted:
+0). Delta: **+0 files.**

Non-goals for every step: no orchestrator prompt-assembly edits
(R1.1 — tunnel is a separate stream provider behind the existing
front door that returns per round-trip and never loops), no new
endpoint or auth flow, no vendor credential handling, no libfx SDK
surface (R5.4 note required before any future SDK exposure). Binary
size and startup-latency discipline per `AGENTS.md`: reuse
`transport.zig`/`gateway_client` bounded-operation helpers rather
than copying them; selection adds env/setting reads only, no startup
network (R2.2).

## 10. Test plan

Gate tests use a local fake appliance router with scripted SSE — no
live network, no credentials, no real model (R7.3), following the
existing Constellation e2e fixture pattern.

Unit (`zig build test-constellation`, in the new downstream files):

1. Selection: precedence flag > env > setting > off; alias/`auto`
   rejected by name; HTTPS allowed for any host; plain HTTP allowed
   only for loopback; missing `raw-tunnel-v1` refused.
2. Serializer: body never contains `instructions`, `tools`, or a
   signaling envelope; input shapes match section 8.3 (a)/(b)/(c)
   exactly; oversize handoff rejected client-side.
3. Reducer: every section 8.4 event maps to the intended sink/render
   event; unknown events ignored; stream ending without a terminal
   event fails visibly; checkpoint terminal carries its id/kind;
   usage nulls preserved, never fabricated.
4. Sidecar: round-trip, atomic-rename failure leaves prior file
   intact, newer-version file opened read-only.
5. Handoff renderer: budget enforcement, newest-first retention,
   tool lines summarised without raw output, switch notice emitted.
6. Fuzz: `std.testing.fuzz` target over tunnel SSE/event parsing
   (R3.2) with corpus entry.

E2E (`tests/e2e/cxn-raw-tunnel.test.ts`):

7. Harness regression: tunnel off sends today's instructions/tools
   byte-for-byte against the stub recording.
8. Text turn: stub streams text/reasoning/usage; recorded request
   has no instructions/tools/turn-context/signaling; TUI and ACP
   transcripts show the turn; binding persisted.
9. Tool activity: stub streams `tool_start`/`tool_output`/
   `tool_end` (including a subagent pair); transcript and ACP
   tool-call updates render them; stub asserts `cxn` sent no tool
   results back.
10. Checkpoint round-trip: permission checkpoint → ACP
    `session/request_permission` → deny answer → continuation
    streams to completion; question checkpoint with options →
    selected answer → completion; answer with unknown checkpoint
    id → `unknown_checkpoint` shown, turn ended visibly.
11. Switch and expiry: A → B carries handoff item and byte-identical
    user turn; B → A resumes with no handoff resent; stub-forced
    `session_expired` triggers exactly one reseeded retry with the
    same `client_turn_id`.
12. Refusals: plain HTTP to another host and missing capability refuse
    pre-turn with zero tunnel requests sent; `capacity_exhausted`,
    `queue_timeout`, `login_required` each render their message and
    send no retry; cancel mid-stream reaches the stub as disconnect
    and no further request follows.

Manual verification per `AGENTS.md` Declaring Work Ready before
claiming any step ready: ReleaseSafe build, focused tests,
`zig build test-constellation`, run `./zig-out/bin/cxn` against the
fake appliance through one TUI and one ACP interaction, clean
stderr. Live appliance verification is credentialed and coordinated
with the router thread; not claimed here.

## 11. Settled questions, concrete proposals, and what remains open

Settled by operator decision (v1 numbering): 1 (agy omitted until
real binary), 2 (D4: no client-side hosting at all), 3 (moot as
asked; sessionful native sessions required, section 8.5), 4 (D4:
Muse runs its own tools router-side; text-only in `cxn` until
advertised), 6 (workspace capture: dropped in tunnel mode — the
runtime's tool events are the display record; `cxn` capture would
diff the appliance-adjacent local tree for no prompt purpose),
7 (bounded notice, no approval step, section 7.3), 9 (aliases and
`auto` rejected in v1), 10 (section 4.1a).

Concrete proposals for the four questions left to this design:

8. **Images.** The router attests per offer via catalog
   `image_input` (`native` / `text_only` / `rejected`, section
   8.1). `native`: forward attachments unaltered in Responses
   content parts. `text_only`: `cxn` shows a pre-turn notice
   ("<runtime> cannot receive images in tunnel mode; attachments
   will be dropped") and sends the text turn only — dropping is
   announced, never silent (R3.8). `rejected`: `cxn` refuses the
   turn before sending with the runtime and model named. `cxn`
   never converts, describes, or placeholders images itself.
11. **Subagents and questions.** Subagents render as nested tool
   activity: `subagent_start`/`subagent_end` events paired with a
   `tool_start` of kind `subagent` (section 8.4), displayed as an
   indented transcript block with its own tool events beneath it,
   and as ACP tool-call updates with the parent tool id. Questions
   use the checkpoint relay (section 6) through the existing TUI
   question surface and the ACP client question flow in relay form;
   no new surface is invented.
12. **Binding storage.** Downstream sidecar
   `~/.fx/tunnel-sessions/<sha256>.json` owned by
   `src/constellation/tunnel.zig` (step 3, section 9), avoiding any
   `session_codec.zig` change and its patch-surface cost.
5. **Permission relay shape.** Section 8.4 `checkpoint_answer`
   round-trip on the next `POST /responses` for the same binding;
   checkpoint-terminal streams (no long-lived bidirectional socket
   in v1); `auto`/`full-access` do not auto-answer (section 6).

Remaining open questions:

1. Claude Code checkpoint mechanics: which vendor surface pauses
   Claude for permission/question mid-turn headlessly on the pinned
   version, and does answering continue the same process or require
   session resume? The contract is agnostic; the router spike
   decides.
2. Codex sessionful threads: lifetime, resume surface, and tool
   enablement flags on the pinned `codex app-server` version
   (router-side spike, second in order).
3. Muse: which flags enable its own tools and sessionful runs on
   the pinned version, replacing `--disable-*`/`--no-session-log`?
4. Checkpoint timeout value and expiry behaviour per runtime
   (router default proposal: 10 minutes, then `notice` + session
   end), and whether expiry preserves the binding for resume.
5. Handoff seeding quality for Claude: first-user-message seeding
   (proposed) versus any supported session-import surface the
   pinned binary offers.
6. Whether `/tunnel <runtime> --fresh` syntax is adopted, or fresh
   starts use a separate command form.
7. ACP clients without a question flow: is TUI-prompt fallback
   acceptable for ACP sessions, or must question checkpoints fail
   the turn on such clients?
8. Workspace files: a hosted session's sandbox does not hold the files
   in the user's local workspace. How they get there is undecided.

## 12. Non-goals for Phase 1

- No router changes from this branch.
- No client-side tool execution, parking, or tool-schema sending in
  tunnel mode, under any configuration (D4).
- No Antigravity/Codex-direct/SuperGrok/Cursor/Zen tunnel offers
  until real vendor programs exist.
- No new endpoint, auth flow, vendor login, or credential handling
  in `cxn` (D3).
- No revival of the archived local-console work
  (`src/constellation/tui.zig` and siblings stay frozen).

## 13. Implementation status (Plan A, operator machine)

Implemented in `cxn` on the design branch, verified against a fake
appliance (breadcrumbs: `src/constellation/tunnel.zig`,
`src/constellation/tunnel_transport.zig`,
`tests/e2e/cxn-raw-tunnel.test.ts`):

- Selection: `--tunnel <runtime>` / `CXN_TUNNEL`, with `FX_MODEL` to pin a
  model. The offered models are the catalog entries with `"tunnel": true`
  whose `runtime` matches the selection.
- Gate: HTTPS, or plain HTTP to loopback, plus the `raw-tunnel-v1`
  catalog capability. A session on any other model is refused. `cxn`
  reads the catalog again first, because the router offers a model only
  while a seat can serve it.
- After Stop, the next prompt uses the same `tunnel_session_id` and a
  new `client_turn_id`. For a known binding, `cxn` requests `resume`
  first. If the router returns `session_expired`, the transcript retry
  keeps the new prompt's turn ID. Stopping at a permission or question
  sends a denial.
- Transport/runner: section 8.3 serializer (never instructions or
  tools), section 8.4 SSE reduction, permission checkpoint via ACP
  `session/request_permission`, question checkpoint via direct
  `elicitation/create` where the client supports form elicitation
  (declined otherwise),
  `session_expired` one-time transcript reseed, sidecar state at
  `~/.fx/tunnel-sessions/`. Each turn's prompt and answer text is also
  saved in the normal session, so `session/load` works after a restart.
  Tool activity is not saved there.
  A forked session hands that saved text to its new native session.
- Live T3 wiring on the operator machine: three ACP-registry
  instances (`cxn-opus`, `cxn-astra`, `cxn-ember`) launching
  `~/.t3/bin/cxn-tunnel-*` with `iconUrl` set to the provider logo
  (Anthropic for Opus, Meta for the Muse models), because T3
  resolves one icon per provider instance, not per model.

Not yet live: a hosted router that advertises `raw-tunnel-v1`. Until
`infer.cxn.sh` does, tunnel turns to it are refused with a visible
notice. Interactive TUI tunnel sessions and
`cxn ask --tunnel` are not implemented; ACP/T3 is the v1 surface.
Patch-surface delta for this implementation: +0 upstream-owned
files (all upstream touches are in already-counted hook files).
