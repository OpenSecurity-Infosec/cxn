import { afterEach, describe, expect, test } from "bun:test";
import { spawn as nodeSpawn, type ChildProcess } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const CXN_BIN = resolve(import.meta.dirname, "../../zig-out/bin/cxn");
const TIMEOUT = 30_000;

interface RecordedRequest {
  method: string;
  path: string;
  headers: Record<string, string>;
  body: Record<string, unknown> | null;
}

function tunnelSse(events: Array<Record<string, unknown>>): string {
  return (
    events.map((event) => `event: constellation.${event.kind as string}\ndata: ${JSON.stringify(event.data)}\n\n`).join("") +
    "data: [DONE]\n\n"
  );
}

function ev(kind: string, data: Record<string, unknown>): Record<string, unknown> {
  return { kind, data: { seq: 0, tunnel_session_id: "ts-e2e", runtime_session_id: "rs-1", client_turn_id: "ct-e2e", runtime: "claude-code", ...data } };
}

const TUNNEL_MODELS = [
  { id: "anthropic/claude-opus-5-6", object: "model", owned_by: "claude", runtime: "claude-code", tunnel: true, image_input: "native" },
  { id: "gpt-6.3-astra", object: "model", owned_by: "muse", runtime: "muse-code", tunnel: true, image_input: "text_only" },
  { id: "muse-ember-1.1", object: "model", owned_by: "muse", runtime: "muse-code", tunnel: true, image_input: "native" },
  { id: "constellation/auto", object: "model", owned_by: "constellation" },
  { id: "openai/gpt-5.4", object: "model", owned_by: "codex" },
];

type Turn = string | (() => Response | Promise<Response>);

function errorTurn(status: number, code: string): Turn {
  return () => new Response(JSON.stringify({ error: { code, message: "server text" } }), { status, headers: { "content-type": "application/json" } });
}

function startFakeAppliance(turns: Turn[], options: { tunnelCapability?: boolean; models?: unknown[] } = {}) {
  const requests: RecordedRequest[] = [];
  let turnIndex = 0;
  let skipDenials = false;
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(req) {
      const url = new URL(req.url);
      const headers: Record<string, string> = {};
      req.headers.forEach((value, key) => {
        headers[key.toLowerCase()] = value;
      });
      const text = req.method === "POST" ? await req.text() : "";
      const body = text ? (JSON.parse(text) as Record<string, unknown>) : null;
      requests.push({ method: req.method, path: url.pathname, headers, body });
      if (req.method === "GET" && url.pathname === "/api/v1/models") {
        return new Response(JSON.stringify({ object: "list", data: options.models ?? TUNNEL_MODELS }), {
          status: 200,
          headers: {
            "content-type": "application/json",
            "x-constellation-capabilities": options.tunnelCapability === false ? "signaling-v1" : "signaling-v1, raw-tunnel-v1",
          },
        });
      }
      if (req.method === "POST" && url.pathname === "/api/v1/responses") {
        if (skipDenials && (body!.constellation as any).checkpoint_answer?.decision === "deny") return new Response(JSON.stringify({ error: { code: "unknown_checkpoint", message: "x" } }), { status: 400 });
        const sse = turns[turnIndex++];
        if (!sse) {
          return new Response(JSON.stringify({ error: { code: "no_stub_turn", message: "no stub turn" } }), {
            status: 500,
            headers: { "content-type": "application/json" },
          });
        }
        if (typeof sse === "function") return sse();
        return new Response(sse, { status: 200, headers: { "content-type": "text/event-stream" } });
      }
      return new Response("{}", { status: 404, headers: { "content-type": "application/json" } });
    },
  });
  return { baseUrl: `http://127.0.0.1:${server.port}/api/v1`, requests, stop: () => server.stop(true), skipDenials: () => { skipDenials = true; } };
}

function cleanEnv(overrides: Record<string, string | undefined>): Record<string, string> {
  const env: Record<string, string> = {};
  for (const [key, value] of Object.entries(process.env)) {
    if (value === undefined) continue;
    if (key.startsWith("AI_GATEWAY_") || key.startsWith("VERCEL_") || key.startsWith("FX_") || key.startsWith("CXN_") || key.startsWith("CONSTELLATION_") || key === "XDG_CONFIG_HOME") continue;
    env[key] = value;
  }
  env.FX_AUTO_UPGRADE = "0";
  env.FX_SOUND = "0";
  env.FX_SKIP_ONBOARDING = "1";
  env.NO_COLOR = "1";
  for (const [key, value] of Object.entries(overrides)) {
    if (value === undefined) delete env[key];
    else env[key] = value;
  }
  return env;
}

class AcpClient {
  private proc: ChildProcess;
  private buffer = "";
  private nextId = 1;
  private pending = new Map<number, { resolve: (v: any) => void; reject: (e: Error) => void }>();
  public notifications: Array<{ method: string; params: any }> = [];
  public serverRequests: Array<{ method: string; params: any }> = [];
  public stderr = "";
  /// Returns a result, "ignore" to leave the request open, or undefined for the default.
  public onServerRequest?: (msg: any) => unknown;

  constructor(cwd: string, env: Record<string, string>, args: string[] = []) {
    this.proc = nodeSpawn(CXN_BIN, ["acp", ...args], { cwd, env, stdio: ["pipe", "pipe", "pipe"] });
    this.proc.stderr?.on("data", (chunk: Buffer) => {
      this.stderr += chunk.toString("utf8");
    });
    this.proc.stdout?.on("data", (chunk: Buffer) => {
      this.buffer += chunk.toString("utf8");
      while (true) {
        const newline = this.buffer.indexOf("\n");
        if (newline < 0) break;
        const line = this.buffer.slice(0, newline).trim();
        this.buffer = this.buffer.slice(newline + 1);
        if (!line) continue;
        const msg = JSON.parse(line);
        if (msg.id !== undefined && msg.method === undefined && this.pending.has(msg.id)) {
          const waiter = this.pending.get(msg.id)!;
          this.pending.delete(msg.id);
          waiter.resolve(msg);
        } else if (msg.method && msg.id !== undefined) {
          // Server -> client request (permission / elicitation).
          this.serverRequests.push({ method: msg.method, params: msg.params });
          const custom = this.onServerRequest?.(msg);
          if (custom === "ignore") continue;
          const result = custom ?? (
            msg.method === "session/request_permission"
              ? { outcome: { outcome: "selected", optionId: "reject_once" } }
              : { action: "accept", content: { answer: "yes please" } });
          this.proc.stdin!.write(JSON.stringify({ jsonrpc: "2.0", id: msg.id, result }) + "\n");
        } else if (msg.method) {
          this.notifications.push({ method: msg.method, params: msg.params });
        }
      }
    });
    this.proc.on("exit", (code) => {
      for (const waiter of this.pending.values()) {
        waiter.reject(new Error(`cxn acp exited early with code ${code}; stderr=${this.stderr}`));
      }
      this.pending.clear();
    });
  }

  request(method: string, params: Record<string, unknown> = {}): Promise<any> {
    const id = this.nextId++;
    const payload = JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n";
    return new Promise((resolvePromise, reject) => {
      this.pending.set(id, { resolve: resolvePromise, reject });
      this.proc.stdin!.write(payload);
    });
  }

  notify(method: string, params: Record<string, unknown>): void {
    this.proc.stdin!.write(JSON.stringify({ jsonrpc: "2.0", method, params }) + "\n");
  }

  updates(): any[] {
    return this.notifications.filter((n) => n.method === "session/update").map((n) => n.params.update);
  }

  async kill(): Promise<void> {
    const gone = new Promise((done) => this.proc.once("exit", done));
    this.proc.kill("SIGKILL");
    await gone;
  }

  async close(): Promise<number | null> {
    if (this.proc.exitCode !== null || this.proc.signalCode !== null) return this.proc.exitCode;
    this.proc.stdin?.end();
    return new Promise((resolvePromise) => {
      const timer = setTimeout(() => this.proc.kill("SIGKILL"), 5_000);
      this.proc.once("exit", (code) => {
        clearTimeout(timer);
        resolvePromise(code);
      });
    });
  }
}

const cleanupDirs: string[] = [];
const cleanupRouters: Array<() => void> = [];
const cleanupClients: AcpClient[] = [];

function makeTempEnv(): { homeDir: string; workDir: string } {
  const root = mkdtempSync(join(tmpdir(), "cxn-tunnel-"));
  cleanupDirs.push(root);
  const homeDir = join(root, "home");
  const workDir = join(root, "work");
  mkdirSync(join(homeDir, ".fx"), { recursive: true });
  mkdirSync(workDir, { recursive: true });
  return { homeDir, workDir };
}

afterEach(async () => {
  while (cleanupClients.length > 0) await cleanupClients.pop()!.close();
  while (cleanupRouters.length > 0) cleanupRouters.pop()!();
  while (cleanupDirs.length > 0) rmSync(cleanupDirs.pop()!, { recursive: true, force: true });
});

async function startTunnelSession(appliance: ReturnType<typeof startFakeAppliance>, homeDir: string, workDir: string, resume?: string) {
  const client = new AcpClient(
    workDir,
    cleanEnv({
      HOME: homeDir,
      CXN_ROUTER_URL: appliance.baseUrl,
      CXN_API_KEY: "tunnel-test-key",
      CXN_TUNNEL: "claude-code",
    }),
  );
  cleanupClients.push(client);
  const initResp = await client.request("initialize", { protocolVersion: 1, clientCapabilities: { elicitation: { form: {} } } });
  expect(initResp.error).toBeUndefined();
  const newResp = resume
    ? await client.request("session/load", { sessionId: resume, cwd: workDir, mcpServers: [] })
    : await client.request("session/new", { cwd: workDir, mcpServers: [] });
  expect(newResp.error).toBeUndefined();
  const sessionId = resume ?? (newResp.result.sessionId as string);
  const setModel = await client.request("session/set_config_option", {
    sessionId,
    configId: "model",
    value: "anthropic/claude-opus-5-6",
  });
  expect(setModel.error).toBeUndefined();
  return { client, sessionId, newResp };
}

describe("cxn raw tunnel mode", () => {
  test("acp accepts either tunnel flag spelling without a profile and overrides the environment", async () => {
    for (const args of [["--tunnel", "codex"], ["--tunnel=codex"]]) {
      const { homeDir, workDir } = makeTempEnv();
      const appliance = startFakeAppliance([doneTurn], {
        models: [...TUNNEL_MODELS, { id: "vendor/example", runtime: "codex", tunnel: true }],
      });
      cleanupRouters.push(appliance.stop);
      const client = new AcpClient(workDir, cleanEnv({
        HOME: homeDir, CXN_ROUTER_URL: appliance.baseUrl, CXN_API_KEY: "tunnel-test-key",
        CXN_TUNNEL: "claude-code", FX_MODEL: "vendor/example",
      }), args);
      cleanupClients.push(client);
      await client.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
      const { sessionId, models } = (await client.request("session/new", { cwd: workDir, mcpServers: [] })).result;
      expect(models.availableModels.map((m: any) => m.modelId)).toEqual(["vendor/example"]);
      expect((await client.request("session/prompt", prompt(sessionId))).result.stopReason).toBe("end_turn");
      const requests = appliance.requests.filter((r) => r.path.endsWith("/responses"));
      expect(requests).toHaveLength(1);
      expect(requests[0].headers["x-constellation-tunnel"]).toBe("codex");
      expect((requests[0].body!.constellation as any).runtime).toBe("codex");
      expect(client.stderr).toBe("");
    }
  }, TIMEOUT);

  test("documents the tunnel flag only for cxn acp and rejects invalid values before launch", () => {
    const { homeDir, workDir } = makeTempEnv();
    const env = cleanEnv({ HOME: homeDir, CXN_ROUTER_URL: "http://127.0.0.1:1/api/v1" });
    const run = (bin: string, args: string[]) => Bun.spawnSync([bin, "acp", ...args], { cwd: workDir, env, stdin: "ignore" });
    expect(run(CXN_BIN, ["--help"]).stdout.toString()).toContain("--tunnel <runtime>");
    const fx = resolve(import.meta.dirname, "../../zig-out/bin/fx");
    expect(run(fx, ["--help"]).stdout.toString()).not.toContain("--tunnel");
    expect(run(fx, ["--tunnel", "codex"]).exitCode).toBe(2);
    for (const args of [["--tunnel"], ["--tunnel="], ["--tunnel", "bad/runtime"], ["--tunnel", "--model"]]) {
      const result = run(CXN_BIN, args);
      expect(result.exitCode).toBe(2);
      expect(result.stderr.toString()).toContain("--tunnel");
      expect(result.stdout.toString()).toBe("");
    }
  }, TIMEOUT);

  test("offers only the selected runtime's models and sends an unaltered turn with no instructions or tools", async () => {
    const { homeDir, workDir } = makeTempEnv();
    const appliance = startFakeAppliance([
      tunnelSse([
        ev("notice", { kind: "session_started", text: "started" }),
        ev("reasoning_delta", { delta: "thinking " }),
        ev("text_delta", { delta: "hello " }),
        ev("tool_start", { tool: { id: "t1", name: "Read", kind: "read", summary: "README.md", parent_tool_id: null } }),
        ev("tool_output", { tool_id: "t1", delta: "file body", stream: "stdout" }),
        ev("tool_end", { tool_id: "t1", status: "success", summary: "read 9 bytes" }),
        ev("usage", { usage: { input_tokens: 10, output_tokens: 5, reasoning_tokens: null, cached_input_tokens: null } }),
        ev("completed", { binding_state: "live" }),
      ]),
    ]);
    cleanupRouters.push(appliance.stop);
    const { client, sessionId, newResp } = await startTunnelSession(appliance, homeDir, workDir);

    const modelOpt = newResp.result.configOptions.find((opt: any) => opt.id === "model");
    expect(modelOpt.options.map((o: any) => o.value)).toEqual(["anthropic/claude-opus-5-6"]);

    const promptResp = await client.request("session/prompt", {
      sessionId,
      prompt: [{ type: "text", text: "hello tunnel" }],
    });
    expect(promptResp.error).toBeUndefined();
    expect(promptResp.result.stopReason).toBe("end_turn");

    const updates = client.notifications.filter((n) => n.method === "session/update").map((n) => n.params.update);
    const text = updates.filter((u) => u.sessionUpdate === "agent_message_chunk").map((u) => u.content?.text ?? "").join("");
    expect(text).toContain("hello ");
    expect(updates.some((u) => u.sessionUpdate === "tool_call")).toBe(true);

    const posts = appliance.requests.filter((r) => r.path === "/api/v1/responses");
    expect(posts).toHaveLength(1);
    const body = posts[0].body!;
    expect(body).not.toHaveProperty("instructions");
    expect(body).not.toHaveProperty("tools");
    expect(body.model).toBe("anthropic/claude-opus-5-6");
    const envelope = body.constellation as Record<string, unknown>;
    expect(envelope.mode).toBe("raw_tunnel");
    expect(envelope.runtime).toBe("claude-code");
    expect(envelope.handoff).toBe("fresh");
    expect(body.input).toEqual([{ role: "user", content: "hello tunnel" }]);
    expect(posts[0].headers["x-constellation-tunnel"]).toBe("claude-code");
  }, TIMEOUT);

  test("permission checkpoint round-trips deny as a checkpoint_answer on an empty input", async () => {
    const { homeDir, workDir } = makeTempEnv();
    const appliance = startFakeAppliance([
      tunnelSse([
        ev("tool_start", { tool: { id: "t9", name: "Bash", kind: "shell", summary: "rm -rf build", parent_tool_id: null } }),
        ev("permission_request", { permission: { id: "cp-1", tool_name: "Bash", summary: "rm -rf build", targets: ["build"] } }),
        ev("checkpoint", { checkpoint: { id: "cp-1", kind: "permission" } }),
      ]),
      tunnelSse([
        ev("text_delta", { delta: "understood, skipping that." }),
        ev("completed", { binding_state: "live" }),
      ]),
    ]);
    cleanupRouters.push(appliance.stop);
    const { client, sessionId } = await startTunnelSession(appliance, homeDir, workDir);

    const promptResp = await client.request("session/prompt", {
      sessionId,
      prompt: [{ type: "text", text: "clean the build dir" }],
    });
    expect(promptResp.error).toBeUndefined();
    expect(promptResp.result.stopReason).toBe("end_turn");
    expect(client.serverRequests.some((r) => r.method === "session/request_permission")).toBe(true);

    const posts = appliance.requests.filter((r) => r.path === "/api/v1/responses");
    expect(posts).toHaveLength(2);
    const answerEnv = posts[1].body!.constellation as any;
    expect(answerEnv.checkpoint_answer.checkpoint_id).toBe("cp-1");
    expect(answerEnv.checkpoint_answer.decision).toBe("deny");
    expect(posts[1].body!.input).toEqual([]);
  }, TIMEOUT);

  test("refuses before any turn when the router does not advertise raw-tunnel-v1", async () => {
    const { homeDir, workDir } = makeTempEnv();
    const appliance = startFakeAppliance([], { tunnelCapability: false });
    cleanupRouters.push(appliance.stop);
    const { client, sessionId } = await startTunnelSession(appliance, homeDir, workDir);

    const promptResp = await client.request("session/prompt", {
      sessionId,
      prompt: [{ type: "text", text: "hello tunnel" }],
    });
    expect(promptResp.result.stopReason).toBe("refused");
    const noticeText = client.notifications
      .filter((n) => n.method === "session/update")
      .map((n) => n.params.update)
      .filter((u) => u.sessionUpdate === "user_message_chunk" || u.sessionUpdate === "agent_message_chunk" || JSON.stringify(u).includes("raw-tunnel-v1"))
      .map((u) => JSON.stringify(u))
      .join("\n");
    expect(noticeText).toContain("raw-tunnel-v1");
    expect(appliance.requests.filter((r) => r.path === "/api/v1/responses")).toHaveLength(0);
  }, TIMEOUT);

  test("refuses instead of running the harness loop when the session model is not a tunnel model", async () => {
    const { homeDir, workDir } = makeTempEnv();
    const appliance = startFakeAppliance([]);
    cleanupRouters.push(appliance.stop);
    const client = new AcpClient(
      workDir,
      cleanEnv({
        HOME: homeDir,
        CXN_ROUTER_URL: appliance.baseUrl,
        CXN_API_KEY: "tunnel-test-key",
        CXN_TUNNEL: "claude-code",
        FX_MODEL: "anthropic/claude-opus-5-5",
      }),
    );
    cleanupClients.push(client);
    await client.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    const newResp = await client.request("session/new", { cwd: workDir, mcpServers: [] });
    const promptResp = await client.request("session/prompt", {
      sessionId: newResp.result.sessionId,
      prompt: [{ type: "text", text: "hello tunnel" }],
    });
    expect(promptResp.result.stopReason).toBe("refused");
    expect(JSON.stringify(client.notifications)).toContain("does not offer anthropic/claude-opus-5-5 through the selected runtime (claude-code)");
    expect(appliance.requests.filter((r) => r.method === "POST")).toHaveLength(0);
  }, TIMEOUT);

  const prompt = (sessionId: string, text = "go") => ({ sessionId, prompt: [{ type: "text", text }] });
  const answers = (appliance: ReturnType<typeof startFakeAppliance>) =>
    appliance.requests.filter((r) => r.path === "/api/v1/responses").map((r) => (r.body!.constellation as any).checkpoint_answer);
  const permissionTurn = (permission: Record<string, unknown> = {}) =>
    tunnelSse([
      ev("permission_request", { permission: { id: "cp-1", tool_name: "Bash", summary: "ls", targets: [], ...permission } }),
      ev("checkpoint", { checkpoint: { id: "cp-1", kind: "permission" } }),
    ]);
  const questionTurn = (id: string, options: unknown) =>
    tunnelSse([
      ev("user_question", { question: { id, prompt: `Question ${id}?`, options } }),
      ev("checkpoint", { checkpoint: { id, kind: "question" } }),
    ]);
  const doneTurn = tunnelSse([ev("text_delta", { delta: "done" }), ev("completed", { binding_state: "live" })]);

  async function session(turns: Turn[]) {
    const { homeDir, workDir } = makeTempEnv();
    const appliance = startFakeAppliance(turns);
    cleanupRouters.push(appliance.stop);
    return { appliance, ...(await startTunnelSession(appliance, homeDir, workDir)) };
  }

  test("shows the queue position and explains retryable capacity failures", async () => {
    const { client, sessionId } = await session([
      tunnelSse([
        ev("notice", { kind: "queued", position: 3, text: "server wording", notice: { kind: "queued" } }),
        ev("failed", { error: { code: "queue_timeout", message: "server text", retryable: true } }),
      ]),
      errorTurn(429, "capacity_exhausted"),
      doneTurn,
    ]);
    expect((await client.request("session/prompt", prompt(sessionId))).result.stopReason).toBe("refused");
    expect(JSON.stringify(client.updates())).toContain("Waiting for capacity, position 3");
    expect(JSON.stringify(client.updates())).toContain("Timed out waiting for capacity");
    expect((await client.request("session/prompt", prompt(sessionId))).result.stopReason).toBe("refused");
    expect(JSON.stringify(client.updates())).toContain("No capacity for another native session");
    expect((await client.request("session/prompt", prompt(sessionId))).result.stopReason).toBe("end_turn");
  }, TIMEOUT);

  test("cancelling at a permission or question prompt denies the checkpoint", async () => {
    for (const [turn, method] of [
      [permissionTurn(), "session/request_permission"],
      [questionTurn("cp-1", null), "elicitation/create"],
    ] as const) {
      const { appliance, client, sessionId } = await session([turn, doneTurn]);
      client.onServerRequest = (msg) => {
        expect(msg.method).toBe(method);
        client.notify("session/cancel", { sessionId });
        return "ignore";
      };
      expect((await client.request("session/prompt", prompt(sessionId))).result.stopReason).toBe("cancelled");
      const sent = answers(appliance);
      expect(sent).toHaveLength(2);
      expect(sent[1]).toEqual({ checkpoint_id: "cp-1", kind: method.startsWith("session") ? "permission" : "question", decision: "deny" });
    }
  }, TIMEOUT);

  test("cancels a turn that is waiting in silence", async () => {
    const queued = `event: constellation.notice\ndata: ${JSON.stringify({ kind: "queued", position: 1 })}\n\n`;
    const { client, sessionId } = await session([
      () => new Response(new ReadableStream({ start: (c) => c.enqueue(new TextEncoder().encode(queued)) }), { headers: { "content-type": "text/event-stream" } }),
    ]);
    const pending = client.request("session/prompt", prompt(sessionId));
    while (!JSON.stringify(client.updates()).includes("position 1")) await Bun.sleep(10);
    const start = performance.now();
    client.notify("session/cancel", { sessionId });
    expect((await pending).result.stopReason).toBe("cancelled");
    expect(performance.now() - start).toBeLessThan(5_000);
  }, TIMEOUT);

  test("answers consecutive questions with option ids, free text, or a denial", async () => {
    const options = [{ id: "o1", label: "Red" }, { id: "o2", label: "Blue" }];
    const { appliance, client, sessionId } = await session([
      questionTurn("q1", options), questionTurn("q2", null), questionTurn("q3", options), doneTurn,
    ]);
    const replies = [
      { action: "accept", content: { answer: "o2" } },
      { action: "accept", content: { answer: "any text" } },
      { action: "decline" },
    ];
    client.onServerRequest = () => replies.shift();
    expect((await client.request("session/prompt", prompt(sessionId))).result.stopReason).toBe("end_turn");
    const schemas = client.serverRequests.map((r) => r.params.requestedSchema.properties.answer);
    expect(schemas[0].oneOf).toEqual([{ const: "o1", title: "Red" }, { const: "o2", title: "Blue" }]);
    expect(schemas[1]).not.toHaveProperty("oneOf");
    expect(answers(appliance).slice(1)).toEqual([
      { checkpoint_id: "q1", kind: "question", selected: ["o2"] },
      { checkpoint_id: "q2", kind: "question", answer: "any text" },
      { checkpoint_id: "q3", kind: "question", decision: "deny" },
    ]);
  }, TIMEOUT);

  test("shows a subagent once, across a checkpoint", async () => {
    const { client, sessionId } = await session([
      tunnelSse([
        ev("tool_start", { tool: { id: "a1", name: "Task", kind: "subagent", summary: "Survey", parent_tool_id: null } }),
        ev("subagent_start", { subagent: { id: "a1", label: "Survey", parent_tool_id: null } }),
        ev("permission_request", { permission: { id: "cp-1", tool_name: "Bash", summary: "ls", targets: [] } }),
        ev("checkpoint", { checkpoint: { id: "cp-1", kind: "permission" } }),
      ]),
      tunnelSse([
        ev("subagent_end", { subagent_id: "a1", status: "success", summary: "found" }),
        ev("tool_end", { tool_id: "a1", status: "success", summary: "found" }),
        ev("completed", { binding_state: "live" }),
      ]),
    ]);
    expect((await client.request("session/prompt", prompt(sessionId))).result.stopReason).toBe("end_turn");
    const shown = client.updates().filter((u) => u.toolCallId === "a1");
    expect(shown.map((u) => [u.sessionUpdate, u.status])).toEqual([["tool_call", "pending"], ["tool_call_update", "completed"]]);
  }, TIMEOUT);

  test("permission prompts show the whole command, every target, and hidden characters", async () => {
    const long = "x".repeat(20_000);
    const { client, sessionId } = await session([
      permissionTurn({ summary: `ls\nrm -rf /\u001b[2K\u202e ${long}END`, targets: ["/one", "/two\r"] }), doneTurn,
    ]);
    expect((await client.request("session/prompt", prompt(sessionId))).result.stopReason).toBe("end_turn");
    const call = client.serverRequests[0].params.toolCall;
    const text = call.content[0].content.text;
    expect(text).toContain("Bash\nls\u240a\nrm -rf /\u241b[2K<U+202E> xxx");
    expect(text).toContain("END\n\nTargets:\n- /one\n- /two\u240d");
    expect(call.title).toContain("ls\u240arm -rf /");
    expect(JSON.stringify(client.serverRequests)).not.toContain("\u202e");
  }, TIMEOUT);

  test("cancelling while an answer is being delivered denies the checkpoint", async () => {
    let arrived = () => {};
    const waiting = new Promise<void>((done) => (arrived = done));
    const { appliance, client, sessionId } = await session([
      permissionTurn(), () => { arrived(); return new Promise<Response>(() => {}); }, doneTurn,
    ]);
    client.onServerRequest = () => ({ outcome: { outcome: "selected", optionId: "allow_once" } });
    const pending = client.request("session/prompt", prompt(sessionId));
    await waiting;
    client.notify("session/cancel", { sessionId });
    expect((await pending).result.stopReason).toBe("cancelled");
    expect(answers(appliance).slice(1).map((a) => [a.checkpoint_id, a.decision])).toEqual([["cp-1", "allow"], ["cp-1", "deny"]]);
  }, TIMEOUT);

  test("recovers from a checkpoint an earlier process left open", async () => {
    const { appliance, client, sessionId } = await session([doneTurn, errorTurn(409, "checkpoint_outstanding"), doneTurn]);
    await client.request("session/prompt", prompt(sessionId, "first"));
    expect((await client.request("session/prompt", prompt(sessionId, "second"))).result.stopReason).toBe("end_turn");
    const posts = appliance.requests.filter((r) => r.path === "/api/v1/responses").map((r) => r.body as any);
    expect(posts.map((b) => b.constellation.handoff)).toEqual(["fresh", "resume", "transcript"]);
    expect(posts[2].input[0].handoff_transcript).toBe("user: first\n\nassistant: done\n\n");
    expect(posts[2].input[1].content).toBe("second");
    expect(JSON.stringify(client.updates())).toContain("It was not approved");
  }, TIMEOUT);

  test("loads the conversation in a new process and resumes the native session", async () => {
    const { homeDir, workDir } = makeTempEnv();
    const appliance = startFakeAppliance([doneTurn, errorTurn(502, "runtime_failed"), doneTurn]);
    cleanupRouters.push(appliance.stop);
    const first = await startTunnelSession(appliance, homeDir, workDir);
    expect((await first.client.request("session/prompt", prompt(first.sessionId, "remember me"))).result.stopReason).toBe("end_turn");
    expect((await first.client.request("session/prompt", prompt(first.sessionId, "this one fails"))).result.stopReason).toBe("refused");
    await first.client.close();
    const second = await startTunnelSession(appliance, homeDir, workDir, first.sessionId);
    const replayed = JSON.stringify(second.client.updates());
    expect(replayed).toContain("remember me");
    expect(replayed).toContain("done");
    expect(replayed).toContain("this one fails");
    expect((await second.client.request("session/prompt", prompt(first.sessionId))).result.stopReason).toBe("end_turn");
    const envelopes = appliance.requests.filter((r) => r.path === "/api/v1/responses").map((r) => r.body!.constellation as any);
    expect(envelopes.map((e) => e.handoff)).toEqual(["fresh", "resume", "resume"]);
    expect(envelopes[2].tunnel_session_id).toBe(envelopes[0].tunnel_session_id);
  }, TIMEOUT);

  test("a failed turn and a forked session keep the conversation for the handoff", async () => {
    const { homeDir, workDir } = makeTempEnv();
    const failing = tunnelSse([ev("text_delta", { delta: "changed a.zig" }), ev("failed", { error: { code: "runtime_failed", message: "x" } })]);
    const appliance = startFakeAppliance([failing, errorTurn(409, "session_expired"), doneTurn, doneTurn]);
    cleanupRouters.push(appliance.stop);
    const first = await startTunnelSession(appliance, homeDir, workDir);
    expect((await first.client.request("session/prompt", prompt(first.sessionId, "refactor"))).result.stopReason).toBe("refused");
    expect((await first.client.request("session/prompt", prompt(first.sessionId, "go on"))).result.stopReason).toBe("end_turn");
    await first.client.close();
    const fork = Bun.spawnSync([CXN_BIN, "session", "fork", first.sessionId, "--json"], {
      cwd: workDir, env: cleanEnv({ HOME: homeDir, CXN_ROUTER_URL: appliance.baseUrl, CXN_API_KEY: "tunnel-test-key" }),
    });
    expect(fork.stderr.toString()).toBe("");
    const forkedId = JSON.parse(fork.stdout.toString()).fork_id as string;
    expect(forkedId).not.toBe(first.sessionId);
    const second = await startTunnelSession(appliance, homeDir, workDir, forkedId);
    expect((await second.client.request("session/prompt", prompt(forkedId, "in the fork"))).result.stopReason).toBe("end_turn");
    const inputs = appliance.requests.filter((r) => r.path === "/api/v1/responses").map((r) => r.body!.input as any[]);
    const failed = "user: refactor\n\nassistant: changed a.zig\n\n";
    expect(inputs[2][0].handoff_transcript).toBe(failed);
    expect(inputs[3][0].handoff_transcript).toBe(failed + "user: go on\n\nassistant: done\n\n");
  }, TIMEOUT);

  test("serves a runtime it has never heard of from the router's catalog", async () => {
    const { homeDir, workDir } = makeTempEnv();
    const appliance = startFakeAppliance([doneTurn, doneTurn], {
      models: [...TUNNEL_MODELS, { id: "vendor/new-1", tunnel: true, runtime: "new-runtime" }, { id: "bad/id", tunnel: true, runtime: "a\r\nb" }, { id: "off/one", tunnel: false, runtime: "new-runtime" }],
    });
    cleanupRouters.push(appliance.stop);
    for (const [selection, models] of [["new-runtime", 1], ["auto", 4]] as const) {
      const client = new AcpClient(workDir, cleanEnv({ HOME: homeDir, CXN_ROUTER_URL: appliance.baseUrl, CXN_API_KEY: "tunnel-test-key", CXN_TUNNEL: selection, FX_MODEL: "vendor/new-1" }));
      cleanupClients.push(client);
      await client.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
      const created = await client.request("session/new", { cwd: workDir, mcpServers: [] });
      expect(created.result.configOptions.find((o: any) => o.id === "model").options).toHaveLength(models);
      expect((await client.request("session/prompt", prompt(created.result.sessionId))).result.stopReason).toBe("end_turn");
    }
    const posts = appliance.requests.filter((r) => r.path === "/api/v1/responses");
    expect(posts.map((r) => [r.headers["x-constellation-tunnel"], (r.body!.constellation as any).runtime])).toEqual([["new-runtime", "new-runtime"], ["new-runtime", "new-runtime"]]);
  }, TIMEOUT);

  test("works again once the router offers the model again", async () => {
    const { homeDir, workDir } = makeTempEnv();
    const options = { models: [] as unknown[], tunnelCapability: false };
    const appliance = startFakeAppliance([doneTurn], options);
    cleanupRouters.push(appliance.stop);
    const client = new AcpClient(workDir, cleanEnv({ HOME: homeDir, CXN_ROUTER_URL: appliance.baseUrl, CXN_API_KEY: "tunnel-test-key", CXN_TUNNEL: "claude", FX_MODEL: "anthropic/claude-opus-5-6" }));
    cleanupClients.push(client);
    await client.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    const { sessionId } = (await client.request("session/new", { cwd: workDir, mcpServers: [] })).result;
    expect((await client.request("session/prompt", prompt(sessionId))).result.stopReason).toBe("refused");
    options.models = TUNNEL_MODELS;
    options.tunnelCapability = true;
    expect((await client.request("session/prompt", prompt(sessionId))).result.stopReason).toBe("end_turn");
  }, TIMEOUT);

  test("follows a model that moved to another runtime", async () => {
    const { homeDir, workDir } = makeTempEnv();
    const options = { models: [{ id: "model-1", object: "model", runtime: "claude-code", tunnel: true }] };
    const appliance = startFakeAppliance([errorTurn(400, "runtime_mismatch"), doneTurn], options);
    cleanupRouters.push(appliance.stop);
    const client = new AcpClient(workDir, cleanEnv({ HOME: homeDir, CXN_ROUTER_URL: appliance.baseUrl, CXN_API_KEY: "tunnel-test-key", CXN_TUNNEL: "auto", FX_MODEL: "model-1" }));
    cleanupClients.push(client);
    await client.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    const { sessionId } = (await client.request("session/new", { cwd: workDir, mcpServers: [] })).result;
    options.models = [{ id: "model-1", object: "model", runtime: "codex", tunnel: true }];
    expect((await client.request("session/prompt", prompt(sessionId))).result.stopReason).toBe("refused");
    expect(JSON.stringify(client.notifications)).toContain("Send your message again to refresh the catalog.");
    expect(appliance.requests.filter((r) => r.path.endsWith("/responses"))).toHaveLength(1);
    expect((await client.request("session/prompt", prompt(sessionId))).result.stopReason).toBe("end_turn");
    const turns = appliance.requests.filter((r) => r.path.endsWith("/responses"));
    expect(turns.map((r) => [r.headers["x-constellation-tunnel"], (r.body!.constellation as any).runtime]))
      .toEqual([["claude-code", "claude-code"], ["codex", "codex"]]);
    expect(client.stderr).toBe("");
  }, TIMEOUT);

  test("does not replay an approval or change a pinned runtime after a mismatch", async () => {
    const { homeDir, workDir } = makeTempEnv();
    const options = { models: [TUNNEL_MODELS[0]] };
    const appliance = startFakeAppliance([permissionTurn(), errorTurn(400, "runtime_mismatch")], options);
    cleanupRouters.push(appliance.stop);
    const { client, sessionId } = await startTunnelSession(appliance, homeDir, workDir);
    client.onServerRequest = () => {
      options.models = [{ ...TUNNEL_MODELS[0], runtime: "codex" }];
      return { outcome: { outcome: "selected", optionId: "allow_once" } };
    };
    expect((await client.request("session/prompt", prompt(sessionId))).result.stopReason).toBe("refused");
    expect(JSON.stringify(client.notifications)).toContain("It did not accept your answer.");
    expect((await client.request("session/prompt", prompt(sessionId))).result.stopReason).toBe("refused");
    expect(answers(appliance).map((answer) => answer?.decision)).toEqual([undefined, "allow"]);
  }, TIMEOUT);

  test("tells a new native session what the re-shown turn did", async () => {
    const outstanding = () => new Response(JSON.stringify({ error: {
      code: "checkpoint_outstanding", message: "x", checkpoint: { id: "cp-1", kind: "permission" }, permission: { id: "cp-1", tool_name: "Bash", summary: "ls", targets: [] },
    } }), { status: 409, headers: { "content-type": "application/json" } });
    const { appliance, client, sessionId } = await session([
      permissionTurn(), errorTurn(500, "runtime_failed"), outstanding,
      tunnelSse([ev("text_delta", { delta: "removed it" }), ev("failed", { error: { code: "runtime_failed", message: "x" } })]),
      errorTurn(409, "session_expired"), doneTurn,
    ]);
    client.onServerRequest = () => ({ outcome: { outcome: "selected", optionId: "allow_once" } });
    // The denial that follows a failed answer takes one scripted reply too.
    appliance.skipDenials();
    expect((await client.request("session/prompt", prompt(sessionId, "first"))).result.stopReason).toBe("refused");
    expect((await client.request("session/prompt", prompt(sessionId, "second"))).result.stopReason).toBe("end_turn");
    const last = appliance.requests.filter((r) => r.path === "/api/v1/responses").at(-1)!.body!.input as any[];
    expect(last[0].handoff_transcript).toBe("user: first\n\nassistant: removed it\n\n");
    expect(last[1].content).toBe("second");
  }, TIMEOUT);

  test("shows an earlier process's open prompt again, then sends the new message", async () => {
    const { homeDir, workDir } = makeTempEnv();
    const outstanding = () => new Response(JSON.stringify({ error: {
      code: "checkpoint_outstanding", message: "x", checkpoint: { id: "cp-1", kind: "permission" },
      permission: { id: "cp-1", tool_name: "Bash", summary: "rm -rf build", targets: ["build"] },
    } }), { status: 409, headers: { "content-type": "application/json" } });
    const appliance = startFakeAppliance([permissionTurn(), outstanding, tunnelSse([ev("text_delta", { delta: "old work" }), ev("completed", { binding_state: "live" })]), doneTurn]);
    cleanupRouters.push(appliance.stop);
    const first = await startTunnelSession(appliance, homeDir, workDir);
    await new Promise<void>((crashed) => {
      first.client.onServerRequest = () => { void first.client.kill().then(crashed); return "ignore"; };
      first.client.request("session/prompt", prompt(first.sessionId, "first")).catch(() => {});
    });
    const second = await startTunnelSession(appliance, homeDir, workDir, first.sessionId);
    second.client.onServerRequest = () => ({ outcome: { outcome: "selected", optionId: "allow_once" } });
    expect((await second.client.request("session/prompt", prompt(first.sessionId, "second"))).result.stopReason).toBe("end_turn");
    expect(JSON.stringify(second.client.serverRequests)).toContain("rm -rf build");
    const envelopes = appliance.requests.filter((r) => r.path === "/api/v1/responses").map((r) => ({ ...(r.body!.constellation as any), input: r.body!.input as any[] }));
    expect(envelopes).toHaveLength(4);
    expect(envelopes[2].checkpoint_answer).toEqual({ checkpoint_id: "cp-1", kind: "permission", decision: "allow" });
    expect(envelopes[2].client_turn_id).toBe(envelopes[0].client_turn_id);
    expect(envelopes[3].client_turn_id).toBe(envelopes[1].client_turn_id);
    expect([envelopes[3].handoff, envelopes[3].input[0].content]).toEqual(["resume", "second"]);
  }, TIMEOUT);

  test("after Stop, resumes the native session first and falls back to the transcript", async () => {
    const { appliance, client, sessionId } = await session([
      () => new Response(new ReadableStream({ start: (c) => c.enqueue(new TextEncoder().encode(`event: constellation.text_delta\ndata: ${JSON.stringify({ runtime_session_id: "rs-1", delta: "partial" })}\n\n`)) }), { headers: { "content-type": "text/event-stream" } }),
      errorTurn(409, "session_expired"), doneTurn,
    ]);
    const pending = client.request("session/prompt", prompt(sessionId, "long job"));
    while (!JSON.stringify(client.updates()).includes("partial")) await Bun.sleep(10);
    client.notify("session/cancel", { sessionId });
    expect((await pending).result.stopReason).toBe("cancelled");
    expect((await client.request("session/prompt", prompt(sessionId))).result.stopReason).toBe("end_turn");
    const posts = appliance.requests.filter((r) => r.path === "/api/v1/responses").map((r) => r.body as any);
    expect(posts.map((b) => b.constellation.handoff)).toEqual(["fresh", "resume", "transcript"]);
    expect(posts[1].constellation.tunnel_session_id).toBe(posts[0].constellation.tunnel_session_id);
    expect(posts[1].constellation.client_turn_id).not.toBe(posts[0].constellation.client_turn_id);
    expect(posts[2].constellation.client_turn_id).toBe(posts[1].constellation.client_turn_id);
    expect(posts[2].input[0].handoff_transcript).toBe("user: long job\n\nassistant: partial\n\n");
  }, TIMEOUT);

  test("never offers a permission it cannot show whole", async () => {
    const orphan = tunnelSse([ev("checkpoint", { checkpoint: { id: "cp-1", kind: "permission" } })]);
    const { appliance, client, sessionId } = await session([
      permissionTurn({ summary: "x".repeat(128 * 1024 - 3) + "END" }), doneTurn,
      permissionTurn({ summary: "x".repeat(128 * 1024 + 1) }), doneTurn,
      orphan, doneTurn,
    ]);
    client.onServerRequest = () => ({ outcome: { outcome: "selected", optionId: "allow_once" } });
    for (let i = 0; i < 3; i++) expect((await client.request("session/prompt", prompt(sessionId))).result.stopReason).toBe("end_turn");
    expect(client.serverRequests).toHaveLength(1);
    expect(client.serverRequests[0].params.toolCall.content[0].content.text).toEndWith("xEND");
    expect(answers(appliance).filter(Boolean).map((a) => a.decision)).toEqual(["allow", "deny", "deny"]);
    expect(JSON.stringify(client.updates())).toContain("too long to show in full");
    expect(JSON.stringify(client.updates())).toContain("without its details");
  }, TIMEOUT);

  test("keeps the session after a very long conversation and reseeds it", async () => {
    const long = tunnelSse([ev("text_delta", { delta: "\u20ac\n".repeat(75_000) + "TAIL" }), ev("completed", { binding_state: "live" })]);
    const { appliance, client, sessionId } = await session([long, long, errorTurn(409, "session_expired"), doneTurn]);
    for (let i = 0; i < 3; i++) expect((await client.request("session/prompt", prompt(sessionId))).result.stopReason).toBe("end_turn");
    const posts = appliance.requests.filter((r) => r.path === "/api/v1/responses").map((r) => r.body as any);
    expect(posts.map((b) => b.constellation.handoff)).toEqual(["fresh", "resume", "resume", "transcript"]);
    expect(new Set(posts.map((b) => b.constellation.tunnel_session_id)).size).toBe(1);
    expect(posts[3].input[0].handoff_transcript).toEndWith("TAIL\n\n");
    expect(posts[3].input[0].handoff_transcript.length).toBeGreaterThan(30_000);
  }, TIMEOUT);

  test("refuses plain HTTP to another machine without sending anything", async () => {
    const { homeDir, workDir } = makeTempEnv();
    const appliance = startFakeAppliance([]);
    cleanupRouters.push(appliance.stop);
    // Reaches the fake router through a host that is not a loopback name.
    const client = new AcpClient(workDir, cleanEnv({
      HOME: homeDir, CXN_ROUTER_URL: appliance.baseUrl.replace("127.0.0.1", "0.0.0.0"), CXN_API_KEY: "tunnel-test-key",
      CXN_TUNNEL: "claude-code", FX_MODEL: "anthropic/claude-opus-5-6",
    }));
    cleanupClients.push(client);
    await client.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    const created = await client.request("session/new", { cwd: workDir, mcpServers: [] });
    const reply = await client.request("session/prompt", prompt(created.result.sessionId));
    expect(reply.result.stopReason).toBe("refused");
    expect(JSON.stringify(client.updates())).toContain("needs an https:// router URL");
    expect(appliance.requests.filter((r) => r.method === "POST")).toHaveLength(0);
  }, TIMEOUT);
});
