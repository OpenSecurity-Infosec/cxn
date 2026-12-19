# Raw tunnel mode — design (Phase 1)

Status: investigation and design only. No code in this document is shipped.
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

Two facts follow. First, the only runtime that executes tools at all
in a useful sense today is Claude, and it does so by parking calls
back to the harness — the harness-executes pattern already exists and
is proven against a real vendor binary. Second, Codex and Muse today
are text-only turns: joining them in tunnel mode with local tool
execution requires router work to let their runtimes delegate tool
calls (Codex app-server dynamic tools or equivalent; Muse's supported
delegation surface), not just `cxn` work. Section 5 decides how to
sequence that.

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

Values are router runtime ids: `off` (default, today's harness
behavior), `claude-code`, `codex`, `muse-code`, `antigravity`, and
`auto` (router picks the runtime that serves the selected model).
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

### 4.2 What goes on the wire per turn

Tunnel mode reuses `POST /responses` and the existing Responses SSE
reduction path (section 8 argues why not a new endpoint), with these
differences, serialized by a new downstream transport
(`src/constellation/tunnel.zig`, section 9):

- `instructions`: absent. Not empty-string-with-fallback: the
  tunnel serializer never writes the field, and never writes
  "You are a helpful assistant.".
- `input`: exactly the user's turn, unaltered — the raw text and
  attachments as submitted — plus, when resuming a parked tool
  checkpoint (section 5), the `function_call_output` items answering
  it. No projected history, no context notes, no steering frames.
  On a runtime switch, the bounded handoff payload of section 7 is
  added as a separate, clearly delimited item (never merged into the
  user's text).
- `tools` / `tool_choice`: absent in `tool_execution: "none"` and
  `"runtime"` modes. In `"client"` mode (section 5) the tunnel sends
  an empty tool list plus the tunnel envelope declaring hosted-tool
  capability; the native runtime's own tool definitions are learned
  from the router's `tool_catalog` event (section 8), not from `cxn`.
  `cxn` never sends fx tool schemas in tunnel mode under any
  configuration.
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
  `client_turn_id`, `tool_execution`, and on switch
  `handoff: "resume"|"transcript"|"fresh"`.
- Headers: the existing client/conversation headers, plus
  `x-constellation-tunnel: <runtime>` and
  `x-constellation-tool-execution: <mode>`. No signaling headers, no
  body signaling envelope from the analyzer.

### 4.3 What is suppressed

Suppressed means the code path that would build it does not run for
a tunneled turn — not that its output is built and then dropped:

- fx system prompt, custom tool guidance, model prompt overlay,
  host instructions, static project context (`AGENTS.md` session
  rules), skill catalog and explicit skill text, toolbox menu.
- `<fx-turn-context>` and `<fx-context-update>` entirely. The native
  runtime builds its own environment context from its own cwd config;
  in client tool-execution mode the router's Claude-style environment
  note (cwd/workspace/OS only) is the one permitted exception,
  because the runtime must know which user's paths the hosted tools
  act on (section 5.3).
- Scoped-rules context notes and all carried-tag escaping.
- fx tool specs, MCP tool hosting, dynamic tools, subagents,
  `ask_user_question`, web search/fetch as `cxn` tools.
- The agent loop beyond one HTTP round-trip per checkpoint: no
  compaction, no recovery retries that alter the turn, no
  error-handler model subturns, no workspace capture for diffing.
  (Capture may still run to render file changes the native runtime's
  tools made locally; that is display, not prompt input — open
  question 6.)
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
today, route telemetry display, and — in client tool-execution mode
only — local tool execution behind `cxn`'s permission engine
(section 5).

## 5. Tool execution: the decision

### 5.1 The three options

**Option A — the native runtime executes tools on the infer host.**
The router enables the runtime's own built-in tools in its seat
workspace. `cxn` sends no schemas and executes nothing.

Tradeoffs: simplest wire (one request, one stream, no checkpoints),
and the runtime runs exactly as its vendor intends — the strongest
"unmodified runtime" story. But infer is a remote service
(`https://infer.cxn.sh` by default). The runtime's workspace on the
infer host is a router temp directory, not the user's checkout. File
reads return the wrong files (or nothing), shell commands run in the
wrong directory, and created files never reach the user's disk. The
user sees a faithful transcript of work done in a workspace they
cannot use. Option A is only correct when the infer host *is* the
workspace host — for example a self-hosted router on the same machine
as the checkout (`CXN_ROUTER_URL` loopback override), or an
`apps01`-style deployment where the workspace, `cxn`, and the router
all live on one machine. A path string asserted by `cxn` cannot prove
that; only the router can assert co-location, and only for its own
host.

**Option B — `cxn` executes tools locally; the runtime parks calls.**
The runtime delegates every tool call to the host over its supported
delegation surface (Claude Code MCP today; Codex app-server dynamic
tools or equivalent; Muse's tool-hosting surface when it exists).
The router parks the session at each tool batch, returns the calls to
`cxn`, `cxn` asks permission (section 6), executes locally in the
user's real workspace through its existing tool implementations,
and returns results on the next round-trip. This generalizes the
Claude pattern that already ships (section 3.1) to every runtime.

Tradeoffs: tools act on the user's real files, permission UX stays
where the user already is, and `cxn` acts as a tool host — a role
every one of these runtimes exposes as a supported interface (MCP,
app-server). The runtime still owns the agent loop, the system
prompt, and every decision; `cxn` only provides hands, the same
relationship as any MCP server host. Costs: the router must hold
live parked sessions (it already does for Claude); Codex and Muse
need new delegation wiring in the router (today they reject or
disable tools, section 3); tool names and schemas differ per runtime,
so `cxn` needs a per-runtime binding from native tool definitions to
local implementations, with unknown tools answered as errors rather
than executed; and each checkpoint is an extra HTTP round-trip,
bounded by the existing park timeout discipline (R2.3, R3.7).

**Option C — negotiated per session.** The tunnel envelope declares
`tool_execution: "client" | "runtime" | "none"`, negotiated against
the router's advertised capabilities (section 8). Default is
`"client"`. `"runtime"` is offered only when the router asserts the
session workspace is on its own host. `"none"` (text-only turn) is
always available and is the only mode Codex/Muse support until their
delegation wiring lands.

### 5.2 Recommendation

**Adopt Option C with `"client"` as the default** and ship in this
sequence:

1. `"none"` for all runtimes — works against today's router for
   Codex and Muse with only the tunnel serializer, and proves the
   suppression guarantees (section 4.3) end to end.
2. `"client"` for Claude Code — the park/resume machinery exists;
   the router change is to accept the tunnel envelope and map
   parked calls to tunnel events instead of chat `tool_calls`.
3. `"client"` for Codex, then Muse and `agy`, as each runtime's
   delegation surface is wired in the router.
4. `"runtime"` only behind an explicit router co-location assertion,
   never by client claim alone.

Rationale: the user's workspace is the source of truth (the fx
system prompt says so today, and it remains true when the prompt is
gone). A tunnel whose tools edit a remote temp directory is a demo,
not a harness replacement. Option B also keeps R4.1 intact without
exceptions: locally executed tools go through
`src/core/permissions/permissions.zig` exactly as harness tools do
today, because they are `cxn` process actions. No permission bypass
is introduced in either direction: native-runtime actions on the
infer host (option A/`"runtime"`) are the runtime's own policy
domain and are surfaced as notices, not silently re-approved by
`cxn` (section 6).

Compliance note: hosting tools for an unmodified runtime through its
supported delegation interface is the MCP-host relationship, not
token repurposing. The runtime binary, its system prompt, and its
loop stay vendor-owned; `cxn` never sees vendor credentials (they
never leave the router, as today) and never constructs a vendor wire
request. This is the condition to re-verify per runtime before
enabling `"client"` (open question 2).

### 5.3 The different-machine case, explicitly

Default deployment: `cxn` on the user's machine, infer at
`infer.cxn.sh`, workspace local. Under `"client"`:

- The native runtime runs in a router temp workspace on the infer
  host. It must never be told its cwd is the user's workspace in any
  way that makes it read its own temp files expecting user files.
  The one permitted environment note (Claude's today: reported
  cwd/workspace/OS) tells the model that tools act in the user's
  environment at the user's paths; tool *results* then carry real
  file contents back. This is exactly the Claude behavior today and
  the note is data about tool hosting, not a `cxn` system prompt.
- Paths in tool arguments are interpreted by `cxn` on the user's
  machine, resolved against the ACP session workspace (never the
  `cxn` process cwd when they differ, matching today's
  `<fx-turn-context>` rule in spirit but enforced by tool resolution,
  not by prompt text).
- Shell tools run on the user's machine behind the existing
  command admission and permission paths (R4.5 parity list applies
  unchanged: locally executed commands are `cxn` commands).
- If the ACP client (T3 Code) and `cxn` are themselves on different
  machines (linked hosts), tool execution still happens where
  `cxn` runs — the machine that owns the session workspace bindings
  today. Tunnel mode adds no new split here.

Under `"runtime"` (co-located only), the router asserts in its
response headers that the runtime workspace is the asserted
workspace root on its host. `cxn` displays a persistent "tools run
remotely" notice. If the assertion is absent, `"runtime"` is refused
before the first turn. `cxn` must not accept a client-supplied path
string as proof of co-location (R4.4: text `cxn` did not write is
data, not authority — applied symmetrically to the router's claim).

### 5.4 Tool binding in `cxn`

In `"client"` mode the router sends a `tool_catalog` event before
the first parked batch: each native tool's id, name, description,
JSON schema, and a capability kind (`read`, `write`, `shell`,
`search`, `other`). `cxn` binds by capability kind first, then by
normalized name, to existing local implementations (indexer-backed
search, file read/write/edit, unified shell). Unknown or unbindable
tools are answered with a structured error result to the runtime
("tool not available in this host") and shown in the transcript;
they are never executed by guessing arguments. Tool ids are
runtime-issued and opaque to `cxn`; results return under the same
ids. Argument and result sizes keep today's caps (R3.7).

## 6. Permissions and approvals

Two distinct permission domains exist in tunnel mode. Conflating
them is the main security risk in this design, so they are kept
separate:

**Domain 1 — tools `cxn` executes locally (`"client"` mode).**
These are `cxn` actions and obey R4.1 without exception. The flow:
router parks a batch → `cxn` maps each call to a permission target →
the existing permission engine decides under the session permission
mode (`ask` / `auto` / `full-access`, TUI `/permissions` modes in
[src/builtins/modes.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/builtins/modes.zig:15)) →
in `ask`, the TUI approval surface or ACP
`session/request_permission` (the existing request path in
[src/acp/jsonrpc.zig](/home/agi/.t3/worktrees/cxn/feat-raw-tunnel-mode-de-6ade181ce124a9e4/src/acp/jsonrpc.zig:627))
asks the user with the runtime's own tool name, arguments summary,
and targets; in `auto`, the existing reviewer may clear or caution
under the same rules as today (a caution holds, never a silent
allow, R4.2); in `full-access`, execution proceeds without a prompt
and the transcript records that permission checks were disabled, as
today. A denial returns a tool error result to the runtime
("denied by user"), which the runtime sees as an ordinary tool
failure. No `cxn` approval is ever sent to the router as a blanket
pre-approval; approvals are per call, per target, as today.

**Domain 2 — actions the native runtime takes on the infer host
(`"runtime"` mode, and runtime-internal actions in any mode).**
These are the vendor runtime's own policy domain. `cxn` cannot veto
them and must not pretend to. The router surfaces them as
`runtime_notice` events (tool executed remotely, file written
remotely) rendered as transcript notices. Where the runtime has its
own approval delegation (a server request over its protocol), the
router relays it as a `permission_request` tunnel event and `cxn`
shows the same TUI/ACP approval surface in *relay* form: the user's
answering is forwarded to the runtime, but the label makes clear the
decision executes remotely. If a runtime offers no delegation, no
prompt is fabricated.

In `"none"` mode there are no tool actions in either domain; any
`permission_request` event is a contract violation and fails the
turn visibly.

Cancel and timeout compose: user cancel closes the HTTP request;
the router kills or parks-expires the native session (R2.4). A
parked session whose human never answers expires under the router's
park timeout and the turn ends with a visible timeout notice
(R2.3) — never an indefinite hang, and never a silent retry of the
tool call (R3.3: never rerun a tool call with an unknown result).

## 7. Model or runtime switch and context handoff

### 7.1 What `cxn` holds

Per tunnel session, persisted in the existing `~/.fx/sessions/`
record (R3.4, R3.5: additive field, old sessions still readable):

- `tunnel_session_id` (client-generated, stable for the session's
  life; distinct from any runtime session id).
- Active selection: `{tunnel: runtime|off, model, tool_execution}`.
- Bindings map: `"<runtime>:<model>" → {router_session_id?, state:
  live|parked|completed|unknown, last_turn_id}`. Router session ids
  are opaque handles the router issues; `cxn` stores but never
  interprets them.
- Transcript: user turns verbatim, assistant text, reasoning
  summaries as displayed, tool calls/results as executed or relayed,
  permission outcomes, usage totals. This is the display transcript
  and the handoff source; it is not resent as context except on an
  explicit switch handoff (section 7.3).
- Parked checkpoint state: pending tool call ids awaiting local
  execution, so a `cxn` restart mid-park can resume execution and
  deliver results (the router-side parked process may have expired;
  then the turn fails visibly as `session_expired`, as Claude does
  today with HTTP 409).

### 7.2 What the router holds

- The live native process/session per binding (parked or idle),
  its native session id, seat, and credential digest (Claude's
  `hub` in `session.go` is the existing model).
- Native conversation memory inside the runtime itself. This is the
  point of tunnel mode: continuity lives in the vendor runtime, not
  in resent history.
- Completed-session records for `--resume`-style continuation,
  keyed by tunnel session + runtime + model + seat (today's Claude
  `Binding` generalizes to this).

### 7.3 Switching

Switches happen only between turns, never mid-turn and never with a
parked batch outstanding (parked calls are first executed, denied,
or the turn is cancelled; only then may the user switch). The user
changes model in the existing picker and/or runtime via `/tunnel`
or the ACP `tunnel`/`model` config options. `cxn` sends the next
turn with the new selection and a `handoff` field:

- `"resume"` — the target binding already exists in the router
  (user switches back to a runtime/model used earlier in this
  session). The router resumes that native session; no transcript
  is sent. Conversation continuity is whatever the runtime kept.
- `"transcript"` — first turn on a new runtime/model. `cxn` sends a
  bounded handoff item (section 8): the tunnel transcript rendered
  as neutral `user`/`assistant` text, capped (suggested initial cap:
  the most recent turns fitting a fixed byte budget, with a visible
  truncation notice in the transcript). The router seeds the fresh
  native session with it as its first context message through the
  runtime's supported session-start surface — never by forging
  native history messages the runtime did not produce. The user's
  actual new turn follows unaltered as its own item.
- `"fresh"` — user explicitly starts over on the new runtime (for
  example a `/tunnel <runtime> --fresh` form, if adopted). No
  handoff payload.

`"resume"` is the default when a binding exists; otherwise
`"transcript"`; `"fresh"` only on explicit request.

### 7.4 What is lost on switch

Stated plainly, because the UX must not oversell continuity:

- Native memory: compaction state, prompt cache, reasoning replay
  items, and any runtime-internal notes do not transfer. Only the
  text transcript transfers, and only in `"transcript"` mode.
- Tool-call identity: ids from the old runtime are meaningless to
  the new one. A tool result can never be delivered across a switch.
- In-flight work: an unanswered parked batch pins the old binding;
  switching requires settling it first (section 7.3).
- Filesystem state under `"runtime"` mode stays in the old runtime's
  remote workspace. Under `"client"` mode files are local and
  unaffected — another reason `"client"` is the default.
- Usage accounting resets per binding in display, though `cxn`
  keeps session totals.

The router restart case: bindings and live/native sessions are lost
router-side. `cxn` detects the router's `session_expired` (or an
unknown-binding error) on the next turn and falls back to
`"transcript"` handoff for that turn, with a visible notice. It
never silently replays the turn (R3.3).

## 8. Router contract proposal (to the router thread)

This is a proposal for the router owners, not a commitment by them.
It is deliberately minimal: reuse `/responses`, extend the existing
`constellation` envelope and header negotiation, add tunnel SSE
events alongside Responses events. A dedicated `/tunnel/*` endpoint
pair was considered and rejected for Phase 1: it would duplicate
auth, admission, seat leasing, billing, and SSE framing that
`/responses` already provides, and every `cxn` transport path
(prepared-body measurement, cancel, telemetry) already terminates
there. If the router later wants a native tunnel stream, the
envelope fields below migrate unchanged.

### 8.1 Negotiation

`GET /models` responses gain a capability token alongside the
existing ones: `x-constellation-capabilities: signaling-v1,
raw-tunnel-v1`. Absent `raw-tunnel-v1`, tunnel mode is unavailable
and `cxn` says so before the first turn (no silent harness
fallback). Catalog entries for tunnel-capable offers gain (additive
fields): `runtime` (for example `"claude-code"`), `tunnel_modes`
(for example `["none","client"]`), and `tool_execution` support.
`cxn` offers only advertised combinations in its pickers.

### 8.2 Request

Headers (additive): `x-constellation-tunnel: <runtime>`,
`x-constellation-tool-execution: none|client|runtime`.

Body: a normal public `/responses` body restricted as in section
4.2, plus envelope fields inside the existing `constellation`
object:

```json
"constellation": {
  "mode": "raw_tunnel",
  "runtime": "claude-code",
  "tunnel_session_id": "ts_…",
  "client_turn_id": "ct_…",
  "tool_execution": "client",
  "handoff": "transcript",
  "handoff_transcript": "…bounded text, only when handoff=transcript…"
}
```

Rules the router must enforce (fail closed, structured errors):

- `mode: "raw_tunnel"` requires the `raw-tunnel-v1` capability, an
  allowlisted `runtime`, and a concrete (non-alias) model served by
  that runtime.
- `instructions` must be absent; present instructions are rejected
  rather than dropped, so a buggy client cannot believe it hid a
  prompt it actually sent (or vice versa).
- `input` is: one user turn, optionally preceded by the handoff
  item, optionally containing `function_call_output` items that
  answer the currently parked batch for this binding — and nothing
  else. Longer histories are rejected, not truncated.
- Tool results must name parked call ids for this binding; unknown
  or cross-binding ids fail the turn (today's Claude
  `claude_runtime_tool_result_unmatched` discipline).
- Session identity is `(tunnel_session_id, runtime, model, seat)`
  router-side; the existing `session-id` /
  `x-constellation-conversation-id` headers continue to carry the
  `cxn` session id for telemetry correlation, while
  `tunnel_session_id` is the tunnel binding key. They will usually
  be equal; keeping both fields lets the router correlate without
  conflating ACP session identity with runtime binding identity.

### 8.3 Response events

Existing Responses SSE events carry text, reasoning, and usage
unchanged. Tunnel events are additive `event:` types on the same
stream (unknown events are ignored by today's reducer, and the
tunnel reducer in `cxn` must ignore unknown *Responses* events it
does not map — both directions fail soft on extensions, hard on
contract violations):

- `constellation.tool_catalog` — once per binding before the first
  parked batch: `{tools: [{id, name, description, input_schema,
  capability}]}`. Only in `"client"` mode.
- `constellation.tool_call` — a parked batch:
  `{batch_id, calls: [{id, name, arguments}]}`. The stream then
  ends the HTTP response normally (checkpoint), exactly as Claude's
  parked `ToolCalls` result ends today's request. The turn is not
  complete; `cxn` executes and sends the next request.
- `constellation.permission_request` — relayed native approval
  (domain 2, section 6): `{id, tool, summary, targets}`. Answer
  returns on the next request as a `function_call_output`-style
  control item naming the id. (Shape to be finalized with the
  router; included here so `cxn`'s ACP relay surface is designed
  against a named event, not an assumption.)
- `constellation.runtime_notice` — `{kind, text}` for remote tool
  execution, session resume/expiry, handoff application, and
  co-location assertions. Notices render in the transcript; they
  are never sent back as prompt content.
- Terminal events: `response.completed` (turn done; includes
  `constellation` routing fields: `runtime_session_id`,
  `binding_state: live|completed`, usage), `response.failed` with
  the existing structured error discipline (stable codes, no
  provider internals — the router's current `Diagnosis` practice).

`cxn` detects a parked checkpoint by `constellation.tool_call`
preceding stream end without `response.completed`. A stream that
ends with neither is a failed turn (R3.1: say what failed).

### 8.4 How infer knows, and trust boundaries

Infer knows a request is a tunnel turn by header + envelope `mode`,
never by client user-agent alone. The router must treat every
tunnel field as untrusted client input (bounded sizes, allowlisted
runtime ids, opaque session ids it echoes but does not parse).
Vendor credentials remain router-side seat secrets, injected into
the native runtime process as today; `cxn` never holds them
(R4.8). The environment note in `"client"` mode carries only
cwd/workspace/OS strings from the session binding — the router
should bound and treat them as labels for tool hosting, not as paths
to open on the infer host.

### 8.5 Per-runtime router work implied

- Claude Code: accept the envelope, map parked batches to
  `constellation.tool_call`, accept results under binding identity,
  emit `tool_catalog` from the MCP bridge definitions. Small.
- Codex: replace the `PrepareInput` text-only restriction for tunnel
  requests with a sessionful app-server thread per binding and a
  delegation surface for tool calls; keep ephemeral threads for
  non-tunnel traffic. Medium-large.
- Muse: a sessionful mode (today: `--no-session-log`, per-turn
  process) plus a supported tool-delegation surface, or
  `"none"`-only until one exists. Medium-large.
- Antigravity: run the real `agy` binary behind the contract.
  Owned by the router thread (open question 1); tunnel mode stays
  unavailable for this runtime until then.

## 9. Fork discipline

All new logic lives under `src/constellation/` (excluded from the
upstream patch-surface count). Upstream files are touched only at
existing downstream hook points, each labeled `downstream-hook` in
the eventual PR description per `docs/cxn/README.md`.

New downstream files:

- `src/constellation/tunnel.zig` — selection resolution
  (flag/env/setting/ACP), session binding map, tunnel agent-stream
  provider (one HTTP round-trip per checkpoint; no loop, no
  compaction, no recovery subturns), tool binding and local
  execution dispatch through existing tool implementations.
- `src/constellation/tunnel_transport.zig` — request serialization
  (section 4.2 restrictions, envelope), SSE extension-event
  reduction (`tool_catalog`, parked `tool_call`,
  `permission_request`, `runtime_notice`), cancel/deadline handling
  reusing `gateway_client` bounded-operation helpers as
  `transport.zig` does today.
- Tests inside both files (`zig build test-constellation`).

Upstream touches (all at points `cxn` already hooks, so most add
zero to the file count):

| File | Change | Already counted? |
|---|---|---|
| `src/main.zig` | Parse `--tunnel`, route to tunnel provider selection (pattern of `--profile` at line 4756 and provider-set selection at 4802) | Yes |
| `src/builtins/commands.zig` | `/tunnel` spec | Yes |
| `src/core/slash_commands/command_specs.zig` or router | Dispatch wiring if not already through counted files | Yes (counted) |
| `src/acp/server.zig` | `tunnel` config option in `configOptions` and `session/set_config_option` handling (existing constellation imports at line 56) | Yes |
| `src/core/cli/cli_surface.zig` | Flag registration if `--tunnel` is not handled in `main.zig` parsing | Yes |
| `scripts/cli_shape_registry.json` | Register `CXN_TUNNEL` / `--tunnel` (R5.1; `check_cli_shape`) | Yes |
| `src/core/session/session_codec.zig` | Persist tunnel selection + bindings additively (R3.5) | **No — +1 file** |
| `src/constellation/bundle.zig` (downstream) | Tunnel bundle variant whose `agent_stream` is the tunnel provider; harness bundle untouched | Downstream, not counted |

Expected `scripts/patch-surface.sh` delta: baseline today is **30
upstream-owned files** (warn budget 12 already exceeded; fail budget
50). Tunnel mode as designed adds **at most 1 new upstream-owned
file** (`session_codec.zig`), for an expected **31**, with the rest
landing in already-counted files or downstream paths. Every effort
must go to keeping it there: if the orchestrator needs a tunnel
branch, that branch belongs behind the existing
`agent_stream_provider` front door (a tunnel provider that does not
loop), not inside `orchestrator.zig`. A tunnel implementation that
requires editing the orchestrator's prompt assembly would add files
and architectural risk (R1.1, R1.4) and should be sent back for
redesign. The R1.4 shared-path rule (CLI, TUI, ACP, libfx share one
code path) is satisfied because tunnel selection resolves once into
session state consumed by the same session runtime on every surface;
libfx gets tunnel mode only if the SDK surface is extended
deliberately (`sdk/README.md` note then required, R5.4) — Phase 1
does not propose SDK exposure.

Binary size: two new downstream files plus small hooks. Estimate
well under the 52,429-byte warning threshold (0.05 MiB) if the
tunnel provider reuses `transport.zig` helpers instead of copying
them; verify with the binary-size workflow numbers when code lands
(no CI run is part of this design phase). Startup latency (R2.2):
selection resolution is env/setting reads only; no network at
startup, no catalog fetch added.

## 10. Test plan

Gate tests use a local fake infer stub and scripted SSE — no live
network, no credentials, no real model (R7.3). The stub follows the
existing Constellation e2e fixture pattern
(`tests/e2e/constellation-harness.test.ts`, downstream-owned).

Unit tests (in the new downstream files):

1. Serializer suppression: tunnel body has no `instructions`, no
   `tools`, no signaling envelope; `input` is exactly one user item
   (plus handoff/tool-output items only in their legal turns);
   workflow-alias models are rejected before serialization.
2. Selection precedence: flag > env > setting > off; unknown runtime
   and unadvertised runtime/model pairs error by name.
3. SSE reduction: text/reasoning/usage deltas map to existing
   stream events; `tool_catalog` binds known capabilities and marks
   unknown tools unbindable; parked `tool_call` ends the round-trip
   as a checkpoint, not a completion; unknown extension events are
   ignored; a stream ending with neither completion nor checkpoint
   fails the turn.
4. Binding map: switch-back selects `"resume"`; first switch selects
   `"transcript"`; parked-batch-outstanding blocks switching;
   restart (`kill -9` of `cxn` mid-park, R3.4) restores checkpoint
   state from the session record.
5. Fuzz: the tunnel SSE/event parser gets a `std.testing.fuzz`
   target and `tests/fuzz/targets.json` entry (R3.2 — every decoder
   of outside bytes). This touches `tests/fuzz/targets.json`
   (upstream-owned, +0 files if that file is already counted;
   verify at implementation time and note the delta).

E2E (new file `tests/e2e/cxn-raw-tunnel.test.ts`, classification:
**intentional exclusion** from the PGSO training corpus — it needs a
scripted fake-router harness and covers a rare opt-in mode; reason
recorded in `scripts/pgso/corpus.json` and mirrored in
`scripts/pgso/tests/test_corpus.py`, plus a shard weight in
`tests/e2e/ci-shard-weights.json`):

6. Harness regression: with tunnel off (default), a scripted turn
   still sends instructions/tools exactly as today (byte-level
   assertions on the stub-recorded request).
7. Tunnel `"none"`: recorded request has no instructions/tools/
   turn-context/signaling; stub replies with text + usage; TUI and
   ACP transcripts show the reply; session record persists the
   binding.
8. Tunnel `"client"` (Claude-shaped stub): stub sends
   `tool_catalog`, then parks on a file-read call; in `ask` mode the
   ACP client receives `session/request_permission`; deny returns
   an error result and the runtime continues; allow executes the
   read locally in the fixture workspace and the result reaches the
   stub under the same call id; `response.completed` ends the turn.
9. Switch: turn on runtime A, switch to runtime B (first turn
   carries handoff, stub asserts the handoff item exists and the
   user turn is byte-identical to what the test submitted), switch
   back to A (stub asserts resume, no handoff resent).
10. Failure paths: router without `raw-tunnel-v1` → clear pre-turn
    error, no harness fallback request sent; `session_expired`
    mid-session → one visible `transcript` retry, no silent replay;
    cancel during a parked batch → stub sees disconnect, transcript
    shows cancellation, no tool executed after cancel (R2.3, R2.4).

Manual verification before claiming ready (per `AGENTS.md` Declaring
Work Ready): build ReleaseSafe, run focused tests, run
`zig build test-constellation`, run the real binary against the
fake stub through one TUI interaction and one ACP interaction, and
confirm stderr is clean. Live-router verification is a separate,
credentialed step owned by the router thread's coordination; this
design does not claim it.

No TLA+ model is proposed for Phase 2: tunnel mode adds no new
two-actor state machine beyond the existing session/binding
persistence (R7.2). If the parked-checkpoint protocol grows a
second actor (router-held live process plus `cxn`-held checkpoint
across restarts), revisit with a model then.

## 11. Open questions

1. **Antigravity binary:** When will the router replace the
   `internal/antigravity` wire reimplementation with the real `agy`
   binary, and will `agy` expose a supported delegation interface
   (ACP, headless tool hosting) compatible with sections 5 and 8?
   Until then, is `antigravity` listed as unavailable in tunnel mode,
   or omitted from the picker entirely?
2. **Compliance per runtime:** For each runtime, does `"client"`
   tool hosting through its delegation surface stay within the
   vendor's terms (Antigravity's in particular), and who signs off —
   router owners, or a separate legal review? Does `"runtime"` mode
   change that answer for any runtime?
3. **Codex delegation:** Which Codex app-server mechanism carries
   parked tool calls and permission relay (dynamic tools, server
   requests, or another surface), and can a sessionful thread
   survive across HTTP round-trips the way Claude's parked process
   does, or must the router hold it open on one long-lived stream?
4. **Muse delegation:** Does Muse expose any supported
   tool-hosting or sessionful mode, or is it `"none"`-only for the
   foreseeable future? What replaces `--no-session-log` and preset
   `empty` for a tunnel session?
5. **Permission relay shape:** For domain-2 approvals (section 6),
   what is the exact event/control-item shape, and which runtimes
   can round-trip an answer mid-turn versus only at a checkpoint?
6. **Workspace capture:** Should `cxn` keep its start/end workspace
   capture in tunnel mode purely for transcript diff display, and
   does that violate the "no agent loop of its own" goal as users
   perceive it?
7. **Handoff fidelity:** What byte/turn budget for
   `handoff_transcript`, who renders it (cxn-side neutral text, as
   proposed, or router-side per-runtime seeding), and must the user
   see and approve it before it is sent on switch?
8. **Images and attachments:** Do tunnel turns forward image
   attachments unaltered on every runtime, or do some runtimes
   require router-side translation that would make the turn
   "altered" in a way the user must be told about?
9. **Alias models:** Is rejecting `constellation/auto|smart|
   efficient` in tunnel mode (section 4.2) the right product call,
   or should `auto` mean "router picks a runtime for this turn"
   with the chosen runtime shown in the transcript?
10. **`"runtime"` co-location proof:** What exactly can the router
    assert (host identity, workspace root equality) that `cxn` can
    verify without trusting a path string, and is that assertion
    strong enough to enable remote tool execution at all in Phase 2?
11. **Subagents and questions:** When a native runtime spawns its
    own subagent or asks the user a question, how do those surface
    in TUI/ACP (nested transcript blocks? plain notices?), and is
    the existing `ask_user_question` ACP flow reusable in relay
    form?
12. **Session codec field:** Is `session_codec.zig` the right owner
    for the binding map, or does an existing downstream-owned
    session sidecar (under `~/.fx/sessions/<id>/`, excluded from
    upstream counts where the format allows) avoid the +1 patch
    surface file?

## 12. Non-goals for Phase 1

- No code, no router changes, no PR. This document is the deliverable.
- No design around the Antigravity wire reimplementation.
- No new endpoint, no new auth flow, no vendor credential handling
  in `cxn`.
- No TUI/ACP visual redesign: tunnel output renders through the
  existing transcript and notification paths.
- No revival of the archived local-console work
  (`src/constellation/tui.zig` and siblings stay frozen).


