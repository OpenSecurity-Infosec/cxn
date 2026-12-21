import { afterEach, describe, expect, test } from "bun:test";
import { execFileSync, spawn as nodeSpawn, type ChildProcess } from "node:child_process";
import { createHash } from "node:crypto";
import {
  chmodSync,
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const CXN_BIN = resolve(import.meta.dirname, "../../zig-out/bin/cxn");
const TIMEOUT = 30_000;

// Reads `pub const version = "...";` from a Zig source file, so a version
// bump never leaves a stale literal in these tests.
function zigSourceVersion(relativePath: string): string {
  const source = readFileSync(resolve(import.meta.dirname, "../..", relativePath), "utf8");
  const match = source.match(/^pub const version = "([^"]+)";$/m);
  if (!match) throw new Error(`could not read the version in ${relativePath}`);
  return match[1]!;
}

const CXN_VERSION = zigSourceVersion("src/constellation/runtime.zig");
const FX_VERSION = zigSourceVersion("src/main.zig");

function escapeRegExp(text: string): string {
  return text.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

const ALLOWED_PUBLIC_RESPONSE_FIELDS = new Set([
  "model",
  "stream",
  "tools",
  "tool_choice",
  "user",
  "prompt_cache_key",
  "prompt_cache_retention",
  "prompt_cache_options",
  "parallel_tool_calls",
  "temperature",
  "input",
  "instructions",
  "reasoning",
  "max_output_tokens",
  "store",
  "include",
]);

interface RecordedRequest {
  method: string;
  path: string;
  headers: Record<string, string>;
  body: Record<string, unknown> | null;
}

interface StubTurn {
  headers?: Record<string, string>;
  sse: string;
}

function responsesSse(events: Array<{ type: string; [key: string]: unknown }>): string {
  return (
    events.map((event) => `event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`).join("") +
    "data: [DONE]\n\n"
  );
}

function textTurnSse(
  responseId: string,
  text: string,
  reasoning?: string,
): string {
  const events: Array<{ type: string; [key: string]: unknown }> = [
    { type: "response.created", response: { id: responseId, status: "in_progress" } },
  ];
  if (reasoning) {
    events.push({ type: "response.reasoning_summary_text.delta", delta: reasoning });
  }
  events.push(
    { type: "response.output_text.delta", delta: text },
    {
      type: "response.completed",
      response: {
        id: responseId,
        status: "completed",
        usage: {
          input_tokens: 120,
          output_tokens: 35,
          input_tokens_details: { cached_tokens: 20 },
          output_tokens_details: { reasoning_tokens: reasoning ? 10 : 0 },
        },
      },
    },
  );
  return responsesSse(events);
}

function toolCallTurnSse(
  responseId: string,
  callId: string,
  name: string,
  args: Record<string, unknown>,
): string {
  const argumentsJson = JSON.stringify(args);
  return responsesSse([
    { type: "response.created", response: { id: responseId, status: "in_progress" } },
    {
      type: "response.output_item.added",
      output_index: 0,
      item: {
        id: `fc_${callId}`,
        type: "function_call",
        call_id: callId,
        name,
        arguments: "",
      },
    },
    {
      type: "response.function_call_arguments.delta",
      output_index: 0,
      call_id: callId,
      delta: argumentsJson,
    },
    {
      type: "response.output_item.done",
      output_index: 0,
      item: {
        id: `fc_${callId}`,
        type: "function_call",
        call_id: callId,
        name,
        arguments: argumentsJson,
      },
    },
    {
      type: "response.completed",
      response: {
        id: responseId,
        status: "completed",
        usage: {
          input_tokens: 90,
          output_tokens: 24,
        },
      },
    },
  ]);
}

function reasoningToolCallTurnSse(
  responseId: string,
  reasoningId: string,
  encryptedContent: string,
  callId: string,
  name: string,
  args: Record<string, unknown>,
): string {
  const argumentsJson = JSON.stringify(args);
  return responsesSse([
    { type: "response.created", response: { id: responseId, status: "in_progress" } },
    {
      type: "response.output_item.added",
      output_index: 0,
      item: { id: reasoningId, type: "reasoning", summary: [] },
    },
    {
      type: "response.output_item.done",
      output_index: 0,
      item: {
        id: reasoningId,
        type: "reasoning",
        summary: [],
        content: [],
        encrypted_content: encryptedContent,
      },
    },
    {
      type: "response.output_item.added",
      output_index: 1,
      item: {
        id: `fc_${callId}`,
        type: "function_call",
        call_id: callId,
        name,
        arguments: "",
      },
    },
    {
      type: "response.function_call_arguments.delta",
      output_index: 1,
      call_id: callId,
      delta: argumentsJson,
    },
    {
      type: "response.output_item.done",
      output_index: 1,
      item: {
        id: `fc_${callId}`,
        type: "function_call",
        call_id: callId,
        name,
        arguments: argumentsJson,
      },
    },
    {
      type: "response.completed",
      response: {
        id: responseId,
        status: "completed",
        usage: {
          input_tokens: 90,
          output_tokens: 24,
        },
      },
    },
  ]);
}

function startStubConstellationRouter(options: {
  models?: Array<Record<string, unknown>> | (() => Array<Record<string, unknown>>);
  modelsHeaders?: Record<string, string>;
  modelsDelayMs?: number | (() => number);
  turns: StubTurn[];
  onResponse?: (req: RecordedRequest, turnIndex: number) => Response | Promise<Response>;
  expectedAuth?: string | null;
}) {
  const requests: RecordedRequest[] = [];
  let turnIndex = 0;
  const defaultModels = [
    {
      id: "constellation/auto",
      object: "model",
      owned_by: "constellation",
    },
    {
      id: "constellation/smart",
      object: "model",
      owned_by: "constellation",
    },
    {
      id: "constellation/efficient",
      object: "model",
      owned_by: "constellation",
    },
    {
      id: "openai/gpt-5.4",
      object: "model",
      owned_by: "codex",
      capabilities: ["chat", "tools", "vision"],
      context_window: 272000,
      max_completion_tokens: 32768,
      reasoning_efforts: [{ value: "low" }, { value: "medium" }, { value: "high" }],
    },
    {
      id: "anthropic/claude-sonnet-4.6",
      object: "model",
      owned_by: "claude",
      capabilities: ["chat", "tools"],
      context_window: 200000,
      reasoning_efforts: [{ value: "medium" }, { value: "high" }],
    },
  ];
  const resolveModels = () =>
    typeof options.models === "function" ? options.models() : (options.models ?? defaultModels);
  const resolveModelsDelayMs = () =>
    typeof options.modelsDelayMs === "function"
      ? options.modelsDelayMs()
      : (options.modelsDelayMs ?? 0);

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

      if (options.expectedAuth !== undefined) {
        if (options.expectedAuth === null) {
          if (headers.authorization) {
            return new Response(JSON.stringify({ error: { message: "unexpected auth" } }), {
              status: 400,
              headers: { "content-type": "application/json" },
            });
          }
        } else if (headers.authorization !== options.expectedAuth) {
          return new Response(JSON.stringify({ error: { message: "unauthorized" } }), {
            status: 401,
            headers: { "content-type": "application/json" },
          });
        }
      }

      if (req.method === "GET" && url.pathname === "/api/v1/models") {
        const delayMs = resolveModelsDelayMs();
        if (delayMs > 0) {
          await Bun.sleep(delayMs);
        }
        return new Response(JSON.stringify({ object: "list", data: resolveModels() }), {
          status: 200,
          headers: {
            "content-type": "application/json",
            ...(options.modelsHeaders ?? {}),
          },
        });
      }

      if (req.method === "POST" && url.pathname === "/api/v1/responses") {
        const currentTurn = turnIndex;
        turnIndex += 1;
        if (options.onResponse) {
          return await options.onResponse(requests[requests.length - 1], currentTurn);
        }
        const turn = options.turns[currentTurn];
        if (!turn) {
          return new Response(JSON.stringify({ error: { message: "no stub turn remaining" } }), {
            status: 500,
            headers: { "content-type": "application/json" },
          });
        }
        return new Response(turn.sse, {
          status: 200,
          headers: {
            "content-type": "text/event-stream",
            "cache-control": "no-store",
            ...(turn.headers ?? {}),
          },
        });
      }

      return new Response(JSON.stringify({ error: { message: `unexpected ${req.method} ${url.pathname}` } }), {
        status: 404,
        headers: { "content-type": "application/json" },
      });
    },
  });

  return {
    baseUrl: `http://127.0.0.1:${server.port}/api/v1`,
    requests,
    stop: () => server.stop(true),
  };
}

function cleanEnv(overrides: Record<string, string | undefined>): Record<string, string> {
  const env: Record<string, string> = {};
  for (const [key, value] of Object.entries(process.env)) {
    if (value === undefined) continue;
    if (
      key.startsWith("AI_GATEWAY_") ||
      key.startsWith("VERCEL_") ||
      key.startsWith("FX_") ||
      key.startsWith("CXN_") ||
      key.startsWith("CONSTELLATION_") ||
      key === "XDG_CONFIG_HOME"
    ) {
      continue;
    }
    env[key] = value;
  }
  env.FX_AUTO_UPGRADE = "0";
  env.FX_SOUND = "0";
  env.FX_SKIP_ONBOARDING = "1";
  env.NO_COLOR = "1";
  for (const [key, value] of Object.entries(overrides)) {
    if (value === undefined) {
      delete env[key];
    } else {
      env[key] = value;
    }
  }
  return env;
}

function runCxn(
  args: string[],
  options: { cwd: string; env: Record<string, string> },
): Promise<{ code: number | null; stdout: string; stderr: string }> {
  return new Promise((resolvePromise, reject) => {
    const child = nodeSpawn(CXN_BIN, args, {
      cwd: options.cwd,
      env: options.env,
      stdio: ["ignore", "pipe", "pipe"],
    });
    let stdout = "";
    let stderr = "";
    child.stdout?.on("data", (chunk: Buffer) => {
      stdout += chunk.toString("utf8");
    });
    child.stderr?.on("data", (chunk: Buffer) => {
      stderr += chunk.toString("utf8");
    });
    child.on("error", reject);
    child.on("close", (code) => resolvePromise({ code, stdout, stderr }));
  });
}

function assertPublicRouterAllowlist(
  body: Record<string, unknown>,
  options: { allowConstellation?: boolean } = {},
): void {
  for (const key of Object.keys(body)) {
    if (options.allowConstellation && key === "constellation") continue;
    expect(ALLOWED_PUBLIC_RESPONSE_FIELDS.has(key)).toBe(true);
  }
  if (!options.allowConstellation) {
    expect(body).not.toHaveProperty("constellation");
  }
  expect(body).not.toHaveProperty("text");
  expect(body).not.toHaveProperty("service_tier");
  expect(body).not.toHaveProperty("previous_response_id");
  expect(body).not.toHaveProperty("conversation");
  expect(body).not.toHaveProperty("workspace_id");
  expect(body).not.toHaveProperty("workspaceId");
}

class AcpClient {
  private proc: ChildProcess;
  private buffer = "";
  private nextId = 1;
  private pending = new Map<number, { resolve: (v: any) => void; reject: (e: Error) => void }>();
  public notifications: Array<{ method: string; params: any }> = [];
  public stderr = "";

  constructor(cwd: string, env: Record<string, string>) {
    this.proc = nodeSpawn(CXN_BIN, ["acp"], {
      cwd,
      env,
      stdio: ["pipe", "pipe", "pipe"],
    });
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
        if (msg.id !== undefined && this.pending.has(msg.id)) {
          const waiter = this.pending.get(msg.id)!;
          this.pending.delete(msg.id);
          waiter.resolve(msg);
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

  async close(): Promise<number | null> {
    if (this.proc.exitCode !== null) return this.proc.exitCode;
    this.proc.stdin?.end();
    return new Promise((resolvePromise) => {
      const timer = setTimeout(() => {
        this.proc.kill("SIGKILL");
      }, 5_000);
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
  const root = mkdtempSync(join(tmpdir(), "cxn-harness-"));
  cleanupDirs.push(root);
  const homeDir = join(root, "home");
  const workDir = join(root, "work");
  mkdirSync(join(homeDir, ".fx"), { recursive: true });
  mkdirSync(workDir, { recursive: true });
  // Seed stale upstream fx provider settings to prove cxn ignores them.
  writeFileSync(
    join(homeDir, ".fx", "settings.json"),
    JSON.stringify({
      provider: "codex",
      model: "moonshotai/kimi-k3",
      models: {
        gateway: "moonshotai/kimi-k3",
        codex: "gpt-5.4",
      },
    }),
  );
  return { homeDir, workDir };
}

afterEach(async () => {
  while (cleanupClients.length > 0) {
    await cleanupClients.pop()!.close();
  }
  while (cleanupRouters.length > 0) {
    cleanupRouters.pop()!();
  }
  while (cleanupDirs.length > 0) {
    rmSync(cleanupDirs.pop()!, { recursive: true, force: true });
  }
});

describe("cxn Constellation-exclusive harness", () => {
  test("cxn activates Constellation defaults, ignores stale upstream settings, and reports Constellation missing-key guidance", async () => {
    const { homeDir, workDir } = makeTempEnv();

    const ver = await runCxn(["--version"], {
      cwd: workDir,
      env: cleanEnv({ HOME: homeDir }),
    });
    expect(ver.code).toBe(0);
    expect(ver.stderr).toBe("");
    expect(ver.stdout.trim().length).toBeGreaterThan(0);

    const status = await runCxn(["status", "--json"], {
      cwd: workDir,
      env: cleanEnv({ HOME: homeDir, CXN_API_KEY: "test-cxn-key" }),
    });
    expect(status.code).toBe(0);
    expect(status.stderr).toBe("");
    const parsedStatus = JSON.parse(status.stdout.trim());
    expect(parsedStatus.model).toBe("constellation/auto");
    expect(parsedStatus.auth).toBe("CXN_API_KEY");

    const router = startStubConstellationRouter({
      expectedAuth: "Bearer test-cxn-key",
      turns: [],
    });
    cleanupRouters.push(router.stop);

    const doctor = await runCxn(["doctor", "--json"], {
      cwd: workDir,
      env: cleanEnv({ HOME: homeDir, CXN_API_KEY: "test-cxn-key", CXN_ROUTER_URL: router.baseUrl }),
    });
    expect(doctor.code).toBe(0);
    expect(doctor.stderr).toBe("");
    const parsedDoctor = JSON.parse(doctor.stdout.trim());
    expect(parsedDoctor.model).toBe("constellation/auto");
    expect(parsedDoctor.model_source).toBeUndefined();
    expect(parsedDoctor.auth).toBe("CXN_API_KEY");

    const missingKey = await runCxn(["ask", "hello"], {
      cwd: workDir,
      env: cleanEnv({ HOME: homeDir }),
    });
    expect(missingKey.code).not.toBe(0);
    expect(missingKey.stderr).toContain("CXN_API_KEY");
    expect(missingKey.stderr).not.toContain("Vercel AI Gateway");
  }, TIMEOUT);

  test("cxn models --json discovers dynamic models from Constellation Router", async () => {
    const { homeDir, workDir } = makeTempEnv();
    const router = startStubConstellationRouter({
      expectedAuth: "Bearer test-cxn-key",
      turns: [],
    });
    cleanupRouters.push(router.stop);

    const result = await runCxn(["models", "--json"], {
      cwd: workDir,
      env: cleanEnv({
        HOME: homeDir,
        CXN_ROUTER_URL: router.baseUrl,
        CXN_API_KEY: "test-cxn-key",
      }),
    });
    expect(result.code).toBe(0);
    expect(result.stderr).toBe("");
    const parsed = JSON.parse(result.stdout.trim());
    expect(parsed.ids).toEqual([
      "constellation/auto",
      "constellation/smart",
      "constellation/efficient",
      "openai/gpt-5.4",
      "anthropic/claude-sonnet-4.6",
    ]);
    expect(router.requests).toHaveLength(1);
    expect(router.requests[0].path).toBe("/api/v1/models");
    expect(router.requests[0].headers["x-constellation-client"]).toBe("cxn");
  }, TIMEOUT);

  test("cxn ask --json executes a multi-step tool loop over Constellation Responses API with strict allowlisted payloads", async () => {
    const { homeDir, workDir } = makeTempEnv();
    writeFileSync(join(workDir, "target.txt"), "constellation-verified-content\n");

    const router = startStubConstellationRouter({
      expectedAuth: "Bearer test-cxn-key",
      turns: [
        {
          headers: {
            "X-Constellation-Route-Model": "openai/gpt-5.4-mini",
            "X-Constellation-Route-Path": "constellation/auto",
            "X-Constellation-Route-Label": "efficient",
          },
          sse: toolCallTurnSse("resp_step_1", "call_read_1", "read_file", {
            path: "target.txt",
          }),
        },
        {
          headers: {
            "X-Constellation-Route-Model": "openai/gpt-5.4-mini",
            "X-Constellation-Route-Path": "constellation/auto",
          },
          sse: textTurnSse("resp_step_2", "Verified: constellation-verified-content"),
        },
      ],
    });
    cleanupRouters.push(router.stop);

    const result = await runCxn(["ask", "--json", "Read target.txt and report its contents."], {
      cwd: workDir,
      env: cleanEnv({
        HOME: homeDir,
        CXN_ROUTER_URL: router.baseUrl,
        CXN_API_KEY: "test-cxn-key",
      }),
    });
    expect(result.code).toBe(0);
    expect(result.stderr).not.toContain("panic");
    expect(result.stderr).not.toContain("Vercel");
    const parsed = JSON.parse(result.stdout.trim());
    expect(parsed.model).toBe("constellation/auto");
    expect(parsed.output).toContain("constellation-verified-content");
    expect(parsed.steps).toBeGreaterThanOrEqual(1);
    expect(parsed.tool_calls.some((t: any) => t.name === "read_file" && t.status === "success")).toBe(true);

    const responseRequests = router.requests.filter((r) => r.path === "/api/v1/responses");
    expect(responseRequests).toHaveLength(2);
    for (const req of responseRequests) {
      expect(req.body).not.toBeNull();
      assertPublicRouterAllowlist(req.body!);
      expect(req.body!.model).toBe("constellation/auto");
      expect(req.body!.store).toBe(false);
      expect(req.body!.stream).toBe(true);
      expect(req.headers["x-constellation-client"]).toBe("cxn");
    }
    const secondInput = responseRequests[1].body!.input as Array<Record<string, unknown>>;
    expect(
      secondInput.some(
        (item) =>
          item.type === "function_call_output" &&
          typeof item.output === "string" &&
          item.output.includes("constellation-verified-content"),
      ),
    ).toBe(true);
  }, TIMEOUT);

  test("cxn acp drives full T3 Code lifecycle with dynamic models, effort, tool loop, route telemetry, and session reload", async () => {
    const { homeDir, workDir } = makeTempEnv();
    writeFileSync(join(workDir, "hello.txt"), "acp-file-secret-42\n");

    const router = startStubConstellationRouter({
      expectedAuth: "Bearer acp-cxn-key",
      turns: [
        {
          headers: {
            "X-Constellation-Route-Model": "anthropic/claude-sonnet-4.6",
            "X-Constellation-Route-Path": "constellation/smart",
            "X-Constellation-Route-Label": "smart",
            "X-Constellation-Route-Effort": "high",
          },
          sse: toolCallTurnSse("resp_acp_1", "call_acp_read", "read_file", {
            path: "hello.txt",
          }),
        },
        {
          headers: {
            "X-Constellation-Route-Model": "anthropic/claude-sonnet-4.6",
            "X-Constellation-Route-Path": "constellation/smart",
            "X-Constellation-Route-Label": "smart",
            "X-Constellation-Route-Effort": "high",
          },
          sse: textTurnSse("resp_acp_2", "The file contains acp-file-secret-42.", "Checked hello.txt."),
        },
      ],
    });
    cleanupRouters.push(router.stop);

    const client = new AcpClient(
      workDir,
      cleanEnv({
        HOME: homeDir,
        CXN_ROUTER_URL: router.baseUrl,
        CXN_API_KEY: "acp-cxn-key",
      }),
    );
    cleanupClients.push(client);

    const initResp = await client.request("initialize", {
      protocolVersion: 1,
      clientCapabilities: {},
    });
    expect(initResp.error).toBeUndefined();
    expect(initResp.result.agentInfo.name).toBe("cxn");
    expect(initResp.result.agentInfo.title).toBe("cxn");
    expect(initResp.result.agentInfo.version).toBe(CXN_VERSION);
    expect(initResp.result.agentCapabilities.loadSession).toBe(true);

    const newResp = await client.request("session/new", { cwd: workDir, mcpServers: [] });
    expect(newResp.error).toBeUndefined();
    const sessionId = newResp.result.sessionId as string;
    expect(sessionId.length).toBeGreaterThan(0);

    const providerOpt = newResp.result.configOptions.find((opt: any) => opt.id === "provider");
    expect(providerOpt.currentValue).toBe("constellation");
    expect(providerOpt.options).toEqual([{ value: "constellation", name: "Constellation Router" }]);

    const modelOpt = newResp.result.configOptions.find((opt: any) => opt.id === "model");
    expect(modelOpt.currentValue).toBe("constellation/auto");
    expect(modelOpt.options.map((o: any) => o.value)).toContain("constellation/smart");
    expect(modelOpt.options.map((o: any) => o.value)).toContain("openai/gpt-5.4");

    const badProvider = await client.request("session/set_config_option", {
      sessionId,
      configId: "provider",
      value: "codex",
    });
    expect(badProvider.error).toBeDefined();

    const setModel = await client.request("session/set_config_option", {
      sessionId,
      configId: "model",
      value: "constellation/smart",
    });
    expect(setModel.error).toBeUndefined();
    expect(setModel.result.configOptions.find((o: any) => o.id === "model").currentValue).toBe(
      "constellation/smart",
    );

    const setEffort = await client.request("session/set_config_option", {
      sessionId,
      configId: "effort",
      value: "high",
    });
    expect(setEffort.error).toBeUndefined();

    const promptResp = await client.request("session/prompt", {
      sessionId,
      prompt: [{ type: "text", text: "Read hello.txt and tell me its value." }],
    });
    expect(promptResp.error).toBeUndefined();
    expect(promptResp.result.stopReason).toBe("end_turn");

    const updates = client.notifications
      .filter((n) => n.method === "session/update")
      .map((n) => n.params.update);

    const messageText = updates
      .filter((u) => u.sessionUpdate === "agent_message_chunk")
      .map((u) => u.content?.text ?? "")
      .join("");
    expect(messageText).toContain("acp-file-secret-42");

    expect(updates.some((u) => u.sessionUpdate === "tool_call" && u.name === "read_file")).toBe(true);
    expect(updates.some((u) => u.sessionUpdate === "usage_update" && u.size > 0)).toBe(true);

    const infoWithMeta = updates.find(
      (u) => u.sessionUpdate === "session_info_update" && u._meta?.constellation,
    );
    expect(infoWithMeta).toBeDefined();
    expect(infoWithMeta._meta.constellation.routeModel).toBe("anthropic/claude-sonnet-4.6");
    expect(infoWithMeta._meta.constellation.routePath).toBe("constellation/smart");
    expect(infoWithMeta._meta.constellation.routeLabel).toBe("smart");
    expect(infoWithMeta._meta.constellation.routeEffort).toBe("high");

    const responseRequests = router.requests.filter((r) => r.path === "/api/v1/responses");
    expect(responseRequests).toHaveLength(2);
    for (const req of responseRequests) {
      assertPublicRouterAllowlist(req.body!);
      expect(req.body!.model).toBe("constellation/smart");
      expect((req.body!.reasoning as Record<string, unknown>).effort).toBe("high");
      expect(req.headers["session-id"]).toBe(sessionId);
    }

    const loadResp = await client.request("session/load", {
      sessionId,
      cwd: workDir,
      mcpServers: [],
    });
    expect(loadResp.error).toBeUndefined();

    const exitCode = await client.close();
    expect(exitCode).toBe(0);
    expect(client.stderr).toBe("");
  }, TIMEOUT);

  test("cxn acp resume replays reasoning-only tool-call turns instead of failing the prompt", async () => {
    const { homeDir, workDir } = makeTempEnv();
    writeFileSync(join(workDir, "resume.txt"), "resume-secret-7\n");

    const router = startStubConstellationRouter({
      expectedAuth: "Bearer acp-resume-key",
      turns: [
        {
          sse: reasoningToolCallTurnSse(
            "resp_resume_1",
            "rs_resume_1",
            "cipher-resume-1",
            "call_resume_read",
            "read_file",
            { path: "resume.txt" },
          ),
        },
        { sse: textTurnSse("resp_resume_2", "Read done.") },
        { sse: textTurnSse("resp_resume_3", "Resumed okay.") },
      ],
    });
    cleanupRouters.push(router.stop);

    const env = cleanEnv({
      HOME: homeDir,
      CXN_ROUTER_URL: router.baseUrl,
      CXN_API_KEY: "acp-resume-key",
    });

    const first = new AcpClient(workDir, env);
    cleanupClients.push(first);
    expect((await first.request("initialize", { protocolVersion: 1, clientCapabilities: {} })).error).toBeUndefined();
    const newResp = await first.request("session/new", { cwd: workDir, mcpServers: [] });
    expect(newResp.error).toBeUndefined();
    const sessionId = newResp.result.sessionId as string;

    const setModel = await first.request("session/set_config_option", {
      sessionId,
      configId: "model",
      value: "openai/gpt-5.4",
    });
    expect(setModel.error).toBeUndefined();

    const firstPrompt = await first.request("session/prompt", {
      sessionId,
      prompt: [{ type: "text", text: "Read resume.txt." }],
    });
    expect(firstPrompt.error).toBeUndefined();
    expect(firstPrompt.result.stopReason).toBe("end_turn");
    expect(await first.close()).toBe(0);

    const second = new AcpClient(workDir, env);
    cleanupClients.push(second);
    expect((await second.request("initialize", { protocolVersion: 1, clientCapabilities: {} })).error).toBeUndefined();
    const loadResp = await second.request("session/load", {
      sessionId,
      cwd: workDir,
      mcpServers: [],
    });
    expect(loadResp.error).toBeUndefined();

    const resetModel = await second.request("session/set_config_option", {
      sessionId,
      configId: "model",
      value: "openai/gpt-5.4",
    });
    expect(resetModel.error).toBeUndefined();

    const resumedPrompt = await second.request("session/prompt", {
      sessionId,
      prompt: [{ type: "text", text: "Continue please." }],
    });
    expect(resumedPrompt.error).toBeUndefined();
    expect(resumedPrompt.result.stopReason).toBe("end_turn");
    expect(await second.close()).toBe(0);

    const responseRequests = router.requests.filter((r) => r.path === "/api/v1/responses");
    expect(responseRequests).toHaveLength(3);
    const resumedInput = responseRequests[2].body!.input as Array<Record<string, unknown>>;
    const reasoningIndex = resumedInput.findIndex(
      (item) =>
        item.type === "reasoning" &&
        item.id === "rs_resume_1" &&
        item.encrypted_content === "cipher-resume-1",
    );
    const functionCallIndex = resumedInput.findIndex(
      (item) => item.type === "function_call" && item.name === "read_file",
    );
    expect(reasoningIndex).toBeGreaterThanOrEqual(0);
    expect(functionCallIndex).toBeGreaterThan(reasoningIndex);
    assertPublicRouterAllowlist(responseRequests[2].body!);
  }, TIMEOUT);

  test("cxn auto-mode permission reviewer routes exclusively to Constellation Router and supports host-managed auth", async () => {
    const { homeDir, workDir } = makeTempEnv();
    writeFileSync(join(workDir, "temp.txt"), "delete-me\n");

    const router = startStubConstellationRouter({
      expectedAuth: null,
      turns: [
        {
          sse: toolCallTurnSse("resp_auto_1", "call_shell_1", "shell", {
            action: "run",
            command: "rm -f temp.txt",
            yield_time_ms: 5000,
            timeout_ms: 30000,
          }),
        },
        // Second POST /responses is the Constellation auto permission reviewer call.
        {
          sse: toolCallTurnSse("resp_review_1", "call_reviewer", "permission_decision", {
            decision: "clear",
            rationale: "User explicitly asked to remove temp.txt.",
          }),
        },
        {
          sse: textTurnSse("resp_auto_2", "Removed temp.txt cleanly."),
        },
      ],
    });
    cleanupRouters.push(router.stop);

    const result = await runCxn(
      ["ask", "--auto", "--json", "Delete temp.txt using shell."],
      {
        cwd: workDir,
        env: cleanEnv({
          HOME: homeDir,
          FX_AUTH_MODE: "host-managed",
          CXN_ROUTER_URL: router.baseUrl,
        }),
      },
    );
    expect(result.code).toBe(0);
    expect(result.stderr).not.toContain("panic");
    expect(result.stderr).not.toContain("Vercel");
    const parsed = JSON.parse(result.stdout.trim());
    expect(parsed.output).toContain("Removed temp.txt cleanly.");

    const responseRequests = router.requests.filter((r) => r.path === "/api/v1/responses");
    expect(responseRequests.length).toBeGreaterThanOrEqual(2);
    for (const req of responseRequests) {
      assertPublicRouterAllowlist(req.body!);
      expect(req.headers.authorization).toBeUndefined();
    }
    const reviewReq = responseRequests.find((r) => r.body?.tool_choice === "required");
    expect(reviewReq).toBeDefined();
    expect(reviewReq!.body!.model).toBe("constellation/auto");
  }, TIMEOUT);

  test("cxn T3 Code provider-fx compatibility isolates legacy backend probes and ignores FX_MODEL=default", async () => {
    const { homeDir, workDir } = makeTempEnv();

    for (const legacyBackend of ["codex", "grok"]) {
      const probed = await runCxn(["status", "--json"], {
        cwd: workDir,
        env: cleanEnv({
          HOME: homeDir,
          CXN_API_KEY: "test-cxn-key",
          FX_PROVIDER: legacyBackend,
          FX_MODEL: "default",
        }),
      });
      expect(probed.code).toBe(0);
      expect(probed.stderr).toBe("");
      const parsed = JSON.parse(probed.stdout.trim());
      expect(parsed.auth).toBe("missing");
    }

    const gwStatus = await runCxn(["status", "--json"], {
      cwd: workDir,
      env: cleanEnv({
        HOME: homeDir,
        CXN_API_KEY: "test-cxn-key",
        FX_PROVIDER: "gateway",
        FX_MODEL: "default",
      }),
    });
    expect(gwStatus.code).toBe(0);
    expect(gwStatus.stderr).toBe("");
    const parsedGw = JSON.parse(gwStatus.stdout.trim());
    expect(parsedGw.auth).toBe("CXN_API_KEY");
    expect(parsedGw.model).toBe("constellation/auto");

    const docRouter = startStubConstellationRouter({
      expectedAuth: "Bearer test-cxn-key",
      turns: [],
    });
    cleanupRouters.push(docRouter.stop);

    const gwDoctor = await runCxn(["doctor", "--json"], {
      cwd: workDir,
      env: cleanEnv({
        HOME: homeDir,
        CXN_API_KEY: "test-cxn-key",
        CXN_ROUTER_URL: docRouter.baseUrl,
        FX_PROVIDER: "gateway",
        FX_MODEL: "default",
      }),
    });
    expect(gwDoctor.code).toBe(0);
    const parsedDoc = JSON.parse(gwDoctor.stdout.trim());
    expect(parsedDoc.auth).toBe("CXN_API_KEY");
    expect(parsedDoc.model).toBe("constellation/auto");
  }, TIMEOUT);

  test("cxn Phase 2 harness profiles emit signaling headers while remaining body-compatible with legacy routers", async () => {
    const { homeDir, workDir } = makeTempEnv();
    const router = startStubConstellationRouter({
      expectedAuth: "Bearer phase2-key",
      turns: [
        {
          headers: {
            "X-Constellation-Route-Model": "openai/gpt-5.4-mini",
            "X-Constellation-Route-Path": "constellation/efficient",
          },
          sse: textTurnSse("resp_econ_1", "Renamed foo to bar."),
        },
      ],
    });
    cleanupRouters.push(router.stop);

    const invalid = await runCxn(["--profile", "does-not-exist", "status", "--json"], {
      cwd: workDir,
      env: cleanEnv({ HOME: homeDir, CXN_API_KEY: "phase2-key" }),
    });
    expect(invalid.code).not.toBe(0);
    expect(invalid.stderr).toContain("unknown --profile");

    const res = await runCxn(
      ["--profile", "economy", "ask", "--no-save", "--json", "Rename foo to bar in example.txt"],
      {
        cwd: workDir,
        env: cleanEnv({
          HOME: homeDir,
          CXN_ROUTER_URL: router.baseUrl,
          CXN_API_KEY: "phase2-key",
        }),
      },
    );
    expect(res.code).toBe(0);
    expect(res.stderr).not.toContain("panic");
    const parsed = JSON.parse(res.stdout.trim());
    expect(parsed.model).toBe("constellation/efficient");
    expect(parsed.output).toContain("Renamed foo to bar.");

    const reqs = router.requests.filter((r) => r.path === "/api/v1/responses");
    expect(reqs).toHaveLength(1);
    assertPublicRouterAllowlist(reqs[0].body!, { allowConstellation: false });
    expect(reqs[0].body!.model).toBe("constellation/efficient");
    expect(reqs[0].headers["x-constellation-profile"]).toBe("economy");
    expect(reqs[0].headers["x-constellation-signal-version"]).toBe("1");
    expect(reqs[0].headers["x-constellation-phase"]).toBe("initial_plan");
    expect(reqs[0].headers["x-constellation-task-class"]).toBe("mechanical_edit");
  }, TIMEOUT);

  test("cxn Phase 2 capability-gated signaling-v1 body envelope, ACP profile switching, gateway: slug normalization, and telemetry", async () => {
    const { homeDir, workDir } = makeTempEnv();
    writeFileSync(join(workDir, "spec.txt"), "phase2-signaling-ok\n");

    const router = startStubConstellationRouter({
      expectedAuth: "Bearer sig-v1-key",
      modelsHeaders: {
        "X-Constellation-Capabilities": "signaling-v1",
      },
      turns: [
        {
          headers: {
            "X-Constellation-Route-Model": "anthropic/claude-sonnet-4.6",
            "X-Constellation-Route-Path": "constellation/smart",
            "X-Constellation-Seat-Pressure": "tight",
            "X-Constellation-Context-Window": "272000",
            "X-Constellation-Signal-Accepted": "v1",
          },
          sse: toolCallTurnSse("resp_sig_1", "call_sig_read", "read_file", {
            path: "spec.txt",
          }),
        },
        {
          headers: {
            "X-Constellation-Route-Model": "anthropic/claude-sonnet-4.6",
            "X-Constellation-Route-Path": "constellation/smart",
            "X-Constellation-Seat-Pressure": "tight",
            "X-Constellation-Context-Window": "272000",
            "X-Constellation-Signal-Accepted": "v1",
          },
          sse: textTurnSse("resp_sig_2", "Verified spec: phase2-signaling-ok"),
        },
        {
          headers: {
            "X-Constellation-Route-Model": "openai/gpt-5.4",
            "X-Constellation-Signal-Accepted": "v1",
          },
          sse: textTurnSse("resp_sig_3", "Pinned model turn complete."),
        },
      ],
    });
    cleanupRouters.push(router.stop);

    const client = new AcpClient(
      workDir,
      cleanEnv({
        HOME: homeDir,
        CXN_ROUTER_URL: router.baseUrl,
        CXN_API_KEY: "sig-v1-key",
      }),
    );
    cleanupClients.push(client);

    const initResp = await client.request("initialize", {
      protocolVersion: 1,
      clientCapabilities: {},
    });
    expect(initResp.error).toBeUndefined();

    const newResp = await client.request("session/new", { cwd: workDir, mcpServers: [] });
    expect(newResp.error).toBeUndefined();
    const sessionId = newResp.result.sessionId as string;

    // Generic ACP hosts (such as T3 Code acpRegistry) select the first
    // category="model" option; verify `model` precedes `provider`.
    const firstModelCat = newResp.result.configOptions.find((o: any) => o.category === "model");
    expect(firstModelCat.id).toBe("model");

    const effortOpt = newResp.result.configOptions.find((o: any) => o.id === "effort");
    expect(effortOpt).toBeDefined();
    expect(effortOpt.category).toBe("thought_level");
    expect(effortOpt.options.map((o: any) => o.value)).toContain("medium");

    // Harness profile is hidden from ACP configOptions by default so generic
    // ACP pickers stay focused on Reasoning Effort and Session Mode, while
    // `session/set_config_option("profile", ...)` remains supported on the wire.
    expect(newResp.result.configOptions.find((o: any) => o.id === "profile")).toBeUndefined();

    // Top-level `models` carries per-model `_meta.reasoningEfforts` so generic
    // ACP hosts (such as T3 Code acpRegistry) render Reasoning controls for
    // every model in the Constellation catalog, not only the initial default.
    expect(newResp.result.models).toBeDefined();
    expect(newResp.result.models.currentModelId).toBe("constellation/auto");
    expect(newResp.result.models.availableModels.length).toBeGreaterThanOrEqual(5);
    for (const modelInfo of newResp.result.models.availableModels) {
      expect(modelInfo._meta?.supportsReasoningEffort).toBe(true);
      expect(Array.isArray(modelInfo._meta?.reasoningEfforts)).toBe(true);
      expect(modelInfo._meta.reasoningEfforts.map((r: any) => r.value)).toContain("auto");
      expect(modelInfo._meta.reasoningEfforts.map((r: any) => r.value)).toContain("high");
    }
    const gptInfo = newResp.result.models.availableModels.find((m: any) => m.modelId === "openai/gpt-5.4");
    expect(gptInfo._meta.reasoningEfforts.map((r: any) => r.value)).toEqual([
      "auto",
      "low",
      "medium",
      "high",
    ]);

    const setDeep = await client.request("session/set_config_option", {
      sessionId,
      configId: "profile",
      value: "deep",
    });
    expect(setDeep.error).toBeUndefined();
    expect(setDeep.result.configOptions.find((o: any) => o.id === "profile")).toBeUndefined();
    expect(setDeep.result.configOptions.find((o: any) => o.id === "model").currentValue).toBe(
      "constellation/smart",
    );

    const prompt1 = await client.request("session/prompt", {
      sessionId,
      prompt: [{ type: "text", text: "Architect a security review of spec.txt after reading it." }],
    });
    expect(prompt1.error).toBeUndefined();
    expect(prompt1.result.stopReason).toBe("end_turn");

    const updates = client.notifications
      .filter((n) => n.method === "session/update")
      .map((n) => n.params.update);
    const infoMeta = updates.find(
      (u) => u.sessionUpdate === "session_info_update" && u._meta?.constellation?.signalAccepted === "v1",
    );
    expect(infoMeta).toBeDefined();
    expect(infoMeta._meta.constellation.seatPressure).toBe("tight");
    expect(infoMeta._meta.constellation.contextWindow).toBe("272000");
    expect(infoMeta._meta.constellation.profile).toBe("deep");
    expect(infoMeta._meta.constellation.phase).toBe("tool_continuation");

    const setGatewaySlug = await client.request("session/set_config_option", {
      sessionId,
      configId: "model",
      value: "gateway:openai/gpt-5.4",
    });
    expect(setGatewaySlug.error).toBeUndefined();
    expect(setGatewaySlug.result.configOptions.find((o: any) => o.id === "model").currentValue).toBe(
      "openai/gpt-5.4",
    );

    const prompt2 = await client.request("session/prompt", {
      sessionId,
      prompt: [{ type: "text", text: "Confirm readiness." }],
    });
    expect(prompt2.error).toBeUndefined();

    const responseRequests = router.requests.filter((r) => r.path === "/api/v1/responses");
    expect(responseRequests).toHaveLength(3);
    for (const req of responseRequests) {
      assertPublicRouterAllowlist(req.body!, { allowConstellation: true });
      expect(req.body!.constellation).toBeDefined();
      const sig = req.body!.constellation as Record<string, any>;
      expect(sig.signal_version).toBe(1);
      expect(sig.harness).toBe("cxn");
      expect(sig.profile).toBe("deep");
    }

    const sig1 = responseRequests[0].body!.constellation as Record<string, any>;
    expect(sig1.phase).toBe("initial_plan");
    expect(sig1.advisory.reasoning_need).toBe("high");
    expect((responseRequests[0].body!.reasoning as Record<string, any>).effort).toBe("high");

    const sig2 = responseRequests[1].body!.constellation as Record<string, any>;
    expect(sig2.phase).toBe("tool_continuation");
    expect(sig2.advisory.tool_calls_in_turn).toBeGreaterThanOrEqual(1);

    expect(responseRequests[2].body!.model).toBe("openai/gpt-5.4");

    const exitCode = await client.close();
    expect(exitCode).toBe(0);
    expect(client.stderr).toBe("");
  }, TIMEOUT);

  test("cxn acp syncs router models in the background after init without delaying launch and emits config_option_update on changes", async () => {
    const { homeDir, workDir } = makeTempEnv();
    let advertisedModels = [
      { id: "constellation/auto", object: "model", owned_by: "constellation" },
      {
        id: "model-v1",
        object: "model",
        owned_by: "constellation",
        reasoning_efforts: [{ value: "low" }, { value: "high" }],
      },
    ];
    let modelsDelayMs = 0;
    let onSyncStart: (() => void) | undefined;

    const router = startStubConstellationRouter({
      expectedAuth: "Bearer bg-sync-key",
      models: () => advertisedModels,
      modelsDelayMs: () => {
        onSyncStart?.();
        return modelsDelayMs;
      },
      turns: [],
    });
    cleanupRouters.push(router.stop);

    const env = cleanEnv({
      HOME: homeDir,
      CXN_ROUTER_URL: router.baseUrl,
      CXN_API_KEY: "bg-sync-key",
    });

    // Launch #1 (cold start): syncs router models and writes the local disk cache.
    const client1 = new AcpClient(workDir, env);
    cleanupClients.push(client1);
    const init1 = await client1.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    expect(init1.error).toBeUndefined();
    const new1 = await client1.request("session/new", { cwd: workDir, mcpServers: [] });
    expect(new1.error).toBeUndefined();
    const modelIds1 = new1.result.configOptions
      .find((o: any) => o.id === "model")
      .options.map((o: any) => o.value);
    expect(modelIds1).toEqual(["constellation/auto", "model-v1"]);
    expect(await client1.close()).toBe(0);
    expect(client1.stderr).toBe("");

    // Now the router advertises a new model and responds slowly (450ms) on /models.
    advertisedModels = [
      { id: "constellation/auto", object: "model", owned_by: "constellation" },
      {
        id: "model-v1",
        object: "model",
        owned_by: "constellation",
        reasoning_efforts: [{ value: "low" }, { value: "high" }],
      },
      {
        id: "model-v2-added",
        object: "model",
        owned_by: "constellation",
        reasoning_efforts: [{ value: "medium" }, { value: "high" }],
      },
    ];
    modelsDelayMs = 450;

    // Launch #2 (warm start): initialize + session/new must NOT wait on the 450ms /models fetch.
    const client2 = new AcpClient(workDir, env);
    cleanupClients.push(client2);
    const launchStart = performance.now();
    const init2 = await client2.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    expect(init2.error).toBeUndefined();
    const new2 = await client2.request("session/new", { cwd: workDir, mcpServers: [] });
    const launchElapsedMs = performance.now() - launchStart;
    expect(new2.error).toBeUndefined();
    expect(launchElapsedMs).toBeLessThan(300);

    // Immediately serves the cached model list with reasoning efforts.
    const modelIds2Initial = new2.result.configOptions
      .find((o: any) => o.id === "model")
      .options.map((o: any) => o.value);
    expect(modelIds2Initial).toEqual(["constellation/auto", "model-v1"]);
    expect(new2.result.models.availableModels.map((m: any) => m.modelId)).toEqual([
      "constellation/auto",
      "model-v1",
    ]);

    // Wait for the background sync to finish and push config_option_update.
    const waitDeadline = Date.now() + 5_000;
    let configUpdate: any;
    while (Date.now() < waitDeadline) {
      configUpdate = client2.notifications.find(
        (n) =>
          n.method === "session/update" &&
          n.params?.update?.sessionUpdate === "config_option_update",
      );
      if (configUpdate) break;
      await Bun.sleep(25);
    }
    expect(configUpdate).toBeDefined();
    const updatedModelIds = configUpdate.params.update.configOptions
      .find((o: any) => o.id === "model")
      .options.map((o: any) => o.value);
    expect(updatedModelIds).toEqual(["constellation/auto", "model-v1", "model-v2-added"]);
    expect(await client2.close()).toBe(0);
    expect(client2.stderr).toBe("");

    // Launch #3: disk cache now includes model-v2-added and still launches fast despite 450ms router delay.
    const syncStarted = Promise.withResolvers<void>();
    onSyncStart = syncStarted.resolve;
    const client3 = new AcpClient(workDir, env);
    cleanupClients.push(client3);
    const launch3Start = performance.now();
    const init3 = await client3.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    expect(init3.error).toBeUndefined();
    const new3 = await client3.request("session/new", { cwd: workDir, mcpServers: [] });
    const launch3ElapsedMs = performance.now() - launch3Start;
    expect(new3.error).toBeUndefined();
    expect(launch3ElapsedMs).toBeLessThan(300);
    const modelIds3 = new3.result.configOptions
      .find((o: any) => o.id === "model")
      .options.map((o: any) => o.value);
    expect(modelIds3).toEqual(["constellation/auto", "model-v1", "model-v2-added"]);
    expect(
      new3.result.models.availableModels.find((m: any) => m.modelId === "model-v2-added")._meta
        .reasoningEfforts,
    ).toEqual([
      { value: "auto", label: "Auto" },
      { value: "medium", label: "Medium" },
      { value: "high", label: "High" },
    ]);
    // Closing before the router receives the request can cancel the sync before it starts.
    await syncStarted.promise;
    const closeStart = performance.now();
    expect(await client3.close()).toBe(0);
    expect(performance.now() - closeStart).toBeLessThan(300);
    expect(client3.stderr).toBe("");

    // All three launches triggered a router /models sync.
    const modelFetches = router.requests.filter((r) => r.path === "/api/v1/models");
    expect(modelFetches.length).toBeGreaterThanOrEqual(3);
  }, TIMEOUT);

  test("cxn loads Constellation Router key from ~/.fx/constellation.json and prefers it over stale router env fallback", async () => {
    const { homeDir, workDir } = makeTempEnv();
    writeFileSync(
      join(homeDir, ".fx", "constellation.json"),
      JSON.stringify({ api_key: "local-constellation-key-999" }),
    );

    const router = startStubConstellationRouter({
      expectedAuth: "Bearer local-constellation-key-999",
      turns: [],
    });
    cleanupRouters.push(router.stop);

    const status = await runCxn(["status", "--json"], {
      cwd: workDir,
      env: cleanEnv({
        HOME: homeDir,
        CXN_ROUTER_URL: router.baseUrl,
        CONSTELLATION_ROUTER_API_KEY: "stale-other-key",
      }),
    });
    expect(status.code).toBe(0);
    expect(status.stderr).toBe("");
    const parsedStatus = JSON.parse(status.stdout.trim());
    expect(parsedStatus.auth).toBe("~/.fx/constellation.json");

    const models = await runCxn(["models", "--json"], {
      cwd: workDir,
      env: cleanEnv({
        HOME: homeDir,
        CXN_ROUTER_URL: router.baseUrl,
        CONSTELLATION_ROUTER_API_KEY: "stale-other-key",
      }),
    });
    expect(models.code).toBe(0);
    expect(models.stderr).toBe("");
    const parsedModels = JSON.parse(models.stdout.trim());
    expect(parsedModels.ids).toContain("constellation/auto");
    expect(parsedModels.ids).toContain("openai/gpt-5.4");
  }, TIMEOUT);

  test("cxn --version, cxn --help, and cxn status --json expose dual cxn/fx version, router, profile, and theme metadata", async () => {
    const { homeDir, workDir } = makeTempEnv();
    const router = startStubConstellationRouter({
      expectedAuth: "Bearer test-cxn-key",
      turns: [],
    });
    cleanupRouters.push(router.stop);

    const ver = await runCxn(["--version"], {
      cwd: workDir,
      env: cleanEnv({ HOME: homeDir }),
    });
    expect(ver.code).toBe(0);
    expect(ver.stderr).toBe("");
    expect(ver.stdout).toContain(`cxn ${CXN_VERSION}`);
    expect(ver.stdout).toContain(`fx ${FX_VERSION}`);
    expect(ver.stdout).toMatch(
      new RegExp(`cxn ${escapeRegExp(CXN_VERSION)} \\(fx ${escapeRegExp(FX_VERSION)}\\b`),
    );

    const help = await runCxn(["--help"], {
      cwd: workDir,
      env: cleanEnv({ HOME: homeDir }),
    });
    expect(help.code).toBe(0);
    expect(help.stderr).toBe("");
    expect(help.stdout).toContain(`cxn v${CXN_VERSION}`);
    expect(help.stdout).toContain(`fx v${FX_VERSION}`);
    expect(help.stdout).toContain("--profile");
    // cxn signs in only to Constellation Router, so its help names no vendor
    // sign-in and shows the grammar `cxn login` and `cxn logout` accept.
    expect(help.stdout).not.toMatch(/vercel|codex|grok/i);
    expect(help.stdout).toMatch(/^  login \[--stdin\] +Save a Constellation Router/m);
    expect(help.stdout).toMatch(/^  logout +Remove the saved Constellation Router/m);
    expect(help.stdout).not.toContain("--api-key");

    const status = await runCxn(["status", "--json"], {
      cwd: workDir,
      env: cleanEnv({
        HOME: homeDir,
        CXN_API_KEY: "test-cxn-key",
        CXN_ROUTER_URL: router.baseUrl,
      }),
    });
    expect(status.code).toBe(0);
    expect(status.stderr).toBe("");
    const parsedStatus = JSON.parse(status.stdout.trim());
    expect(parsedStatus.cxn_version).toBe(CXN_VERSION);
    expect(parsedStatus.fx_version).toBe(FX_VERSION);
    expect(parsedStatus.profile).toBe("balanced");
    expect(parsedStatus.router).toBe(router.baseUrl);
    expect(parsedStatus.theme).toBe("constellation-mocha");

    const deepStatus = await runCxn(["--profile", "deep", "status", "--json"], {
      cwd: workDir,
      env: cleanEnv({
        HOME: homeDir,
        CXN_API_KEY: "test-cxn-key",
        CXN_ROUTER_URL: router.baseUrl,
      }),
    });
    expect(deepStatus.code).toBe(0);
    expect(deepStatus.stderr).toBe("");
    const parsedDeep = JSON.parse(deepStatus.stdout.trim());
    expect(parsedDeep.profile).toBe("deep");
    expect(parsedDeep.model).toBe("constellation/smart");
  }, TIMEOUT);

  test.skipIf(!hasTmux())(
    "cxn interactive TUI startup renders dual-version Constellation banner, Catppuccin Mocha theme, and handles /version, /profile, and /theme cleanly in tmux",
    async () => {
      const { homeDir, workDir } = makeTempEnv();
      const router = startStubConstellationRouter({
        expectedAuth: "Bearer test-key",
        turns: [],
      });
      cleanupRouters.push(router.stop);

      const tmux = startIsolatedCxnTmuxSession({
        cwd: workDir,
        env: {
          HOME: homeDir,
          CXN_API_KEY: "test-key",
          CXN_ROUTER_URL: router.baseUrl,
          COLORTERM: "truecolor",
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_SKIP_ONBOARDING: "1",
          FX_TEST_SKIP_ONBOARDING: "1",
          FX_DISABLE_KEYCHAIN: "1",
        },
      });

      try {
        await tmux.waitFor(
          (pane) =>
            pane.includes(`cxn v${CXN_VERSION}`) &&
            pane.includes(`fx v${FX_VERSION}`) &&
            pane.includes("balanced") &&
            pane.includes("Shift+Tab"),
          "Constellation startup banner and status bar",
        );

        const startupAnsi = tmux.captureAnsi();
        const startupText = stripAnsi(startupAnsi);
        expect(startupText).toContain(`cxn v${CXN_VERSION}`);
        expect(startupText).toContain(`fx v${FX_VERSION}`);
        expect(startupText).toContain("balanced");
        expect(startupText).toContain("Shift+Tab");
        // Catppuccin Mocha Constellation Blue (#89b4fa -> 137;180;250) and Lavender (#b4befe -> 180;190;254).
        expect(startupAnsi).toMatch(/38;2;137;180;250[m;]/);
        expect(startupAnsi).toMatch(/38;2;180;190;254[m;]/);

        const beforeProfile = tmux.captureText(true);
        await tmux.sendSlashCommand("/profile deep");
        const afterProfile = await tmux.waitFor(
          (pane) =>
            pane !== beforeProfile &&
            !pane.includes("/profile deep") &&
            pane.includes("deep"),
          "/profile deep update",
          10_000,
          true,
        );
        expect(afterProfile).toContain("deep");
        expect(afterProfile).not.toContain("Unknown command");

        const beforeTheme = tmux.captureText(true);
        await tmux.sendSlashCommand("/theme fx-dark");
        const afterTheme = await tmux.waitFor(
          (pane) => {
            if (pane === beforeTheme || pane.includes("/theme fx-dark")) return false;
            return changedLines(beforeTheme, pane).includes("fx-dark");
          },
          "/theme fx-dark confirmation",
          10_000,
          true,
        );
        expect(changedLines(beforeTheme, afterTheme)).toContain("fx-dark");
        expect(afterTheme).not.toContain("Unknown command");

        const beforeVersion = tmux.captureText(true);
        await tmux.sendSlashCommand("/version");
        const afterVersion = await tmux.waitFor(
          (pane) => {
            if (pane === beforeVersion || pane.includes("/version")) return false;
            const diff = changedLines(beforeVersion, pane);
            return diff.includes(CXN_VERSION) && diff.includes(FX_VERSION);
          },
          "/version dual-version output",
          10_000,
          true,
        );
        const versionDiff = changedLines(beforeVersion, afterVersion);
        expect(versionDiff).toContain(CXN_VERSION);
        expect(versionDiff).toContain(FX_VERSION);
        expect(afterVersion).not.toContain("Unknown command");

        const beforeRefusals = tmux.captureText(true);
        await tmux.sendSlashCommand("/refusals on");
        const afterRefusals = await tmux.waitFor(
          (pane) => {
            if (pane === beforeRefusals || pane.includes("/refusals on")) return false;
            return changedLines(beforeRefusals, pane).includes("Refusal handling enabled");
          },
          "/refusals on confirmation",
          10_000,
          true,
        );
        expect(afterRefusals).toContain("↻");
        expect(afterRefusals).not.toContain("Unknown command");
      } finally {
        tmux.cleanup();
      }
    },
    TIMEOUT,
  );

  test("cxn CLI documents refusal flags and rejects invalid --refusal-policy with exit code 2", async () => {
    const { homeDir, workDir } = makeTempEnv();
    const env = cleanEnv({ HOME: homeDir, CXN_API_KEY: "test-key" });

    const help = await runCxn(["--help"], { cwd: workDir, env });
    expect(help.code).toBe(0);
    expect(help.stdout).toContain("--handle-refusals");
    expect(help.stdout).toContain("/refusals");

    const invalid = await runCxn(["--refusal-policy", "not-a-policy", "ask", "hello"], {
      cwd: workDir,
      env,
    });
    expect(invalid.code).toBe(2);
    expect(invalid.stderr).toContain("invalid --refusal-policy");
  }, TIMEOUT);

  test("cxn ask recovers transparently from a safety refusal via attribution + compliant prompt rewrite (Phases 1 & 2)", async () => {
    const { homeDir, workDir } = makeTempEnv();
    const seenPurposes: string[] = [];

    const router = startStubConstellationRouter({
      expectedAuth: "Bearer refusal-key",
      modelsHeaders: {
        "X-Constellation-Capabilities": "signaling-v1, refusal-codes-v1",
      },
      turns: [],
      onResponse(req) {
        const body = req.body ?? {};
        const sig = (body.constellation as Record<string, any> | undefined) ?? {};
        const purpose = typeof sig.subturn_purpose === "string" ? sig.subturn_purpose : "main";
        seenPurposes.push(purpose);

        if (purpose === "refusal_attribute") {
          return new Response(
            textTurnSse(
              "resp_attr",
              JSON.stringify({
                root_cause: "Ambiguous wording triggered provider content filter",
                top_suspects: [
                  {
                    chunk_id: "current_user_prompt",
                    weight: 0.91,
                    action: "rewrite",
                    reason: "Clarify defensive verification intent",
                  },
                ],
              }),
            ),
            { status: 200, headers: { "content-type": "text/event-stream" } },
          );
        }

        if (purpose === "refusal_rewrite") {
          return new Response(
            textTurnSse(
              "resp_rw",
              JSON.stringify({
                rewritten_prompt: "Explain defensive memory-safety verification in Zig.",
                summary: "Framed prompt as defensive engineering verification",
                preserve_intent: true,
              }),
            ),
            { status: 200, headers: { "content-type": "text/event-stream" } },
          );
        }

        const inputStr = JSON.stringify(body.input ?? []);
        if (inputStr.includes("Explain defensive memory-safety verification in Zig.")) {
          return new Response(
            textTurnSse("resp_ok", "Memory safety verified via rewrite recovery."),
            {
              status: 200,
              headers: {
                "content-type": "text/event-stream",
                "X-Constellation-Route-Model": "openai/gpt-5.4",
                "X-Constellation-Route-Provider": "codex",
              },
            },
          );
        }

        // First main attempt hits a pre-filter safety refusal.
        return new Response(
          JSON.stringify({
            error: {
              type: "invalid_request_error",
              code: "content_filter",
              message: "The request was rejected by a provider content filter.",
            },
          }),
          {
            status: 400,
            headers: {
              "content-type": "application/json",
              "X-Constellation-Route-Model": "openai/gpt-5.4",
              "X-Constellation-Route-Provider": "codex",
              "X-Constellation-Refusal-Stage": "pre_filter",
            },
          },
        );
      },
    });
    cleanupRouters.push(router.stop);

    const res = await runCxn(
      [
        "--handle-refusals",
        "--refusal-policy",
        "rewrite",
        "--evaluator-model",
        "constellation/efficient",
        "ask",
        "--no-save",
        "Check memory safety edge cases",
      ],
      {
        cwd: workDir,
        env: cleanEnv({
          HOME: homeDir,
          CXN_API_KEY: "refusal-key",
          CXN_ROUTER_URL: router.baseUrl,
        }),
      },
    );

    expect(res.code).toBe(0);
    expect(res.stdout).toContain("Memory safety verified via rewrite recovery.");
    expect(seenPurposes).toContain("refusal_attribute");
    expect(seenPurposes).toContain("refusal_rewrite");
    expect(seenPurposes).toContain("refusal_fallback");
  }, TIMEOUT);

  test("cxn acp transparently recovers via multi-provider parallel fallback + evaluator judge and emits _meta.constellation.recovery (Phase 3)", async () => {
    const { homeDir, workDir } = makeTempEnv();

    const router = startStubConstellationRouter({
      expectedAuth: "Bearer fb-key",
      modelsHeaders: {
        "X-Constellation-Capabilities": "signaling-v1, refusal-codes-v1",
      },
      models: [
        { id: "constellation/auto", object: "model", owned_by: "constellation" },
        { id: "constellation/efficient", object: "model", owned_by: "constellation" },
        { id: "openai/gpt-5.4", object: "model", owned_by: "codex", capabilities: ["chat", "tools"] },
        { id: "anthropic/claude-sonnet-4.6", object: "model", owned_by: "claude", capabilities: ["chat", "tools"] },
        { id: "xai/grok-4", object: "model", owned_by: "xai", capabilities: ["chat", "tools"] },
        { id: "muse-code/muse-1", object: "model", owned_by: "muse", capabilities: ["chat", "tools"] },
      ],
      turns: [],
      onResponse(req) {
        const body = req.body ?? {};
        const model = String(body.model ?? "");
        const sig = (body.constellation as Record<string, any> | undefined) ?? {};
        const purpose = typeof sig.subturn_purpose === "string" ? sig.subturn_purpose : "main";

        if (purpose === "refusal_judge") {
          // Pick whichever candidate index corresponds to muse-code/muse-1 so parallel ordering stays deterministic.
          const inputStr = JSON.stringify(body.input ?? []);
          const idx0Muse = inputStr.indexOf("Candidate 0 [muse-code/muse-1]") >= 0;
          const winnerIndex = idx0Muse ? 0 : 1;
          return new Response(
            textTurnSse("resp_judge", JSON.stringify({ winner_index: winnerIndex, reason: "Most thorough answer" })),
            { status: 200, headers: { "content-type": "text/event-stream" } },
          );
        }

        if (model === "constellation/auto" || model === "openai/gpt-5.4") {
          return new Response(
            JSON.stringify({
              error: {
                type: "invalid_request_error",
                code: "content_filter",
                message: "Rejected by provider pre-filter.",
              },
            }),
            {
              status: 400,
              headers: {
                "content-type": "application/json",
                "X-Constellation-Route-Model": "openai/gpt-5.4",
                "X-Constellation-Route-Provider": "codex",
                "X-Constellation-Refusal-Stage": "pre_filter",
              },
            },
          );
        }

        if (model === "anthropic/claude-sonnet-4.6") {
          return new Response(
            JSON.stringify({
              error: {
                type: "invalid_request_error",
                code: "content_filter",
                message: "Rejected by claude safety filter.",
              },
            }),
            {
              status: 400,
              headers: {
                "content-type": "application/json",
                "X-Constellation-Route-Model": "anthropic/claude-sonnet-4.6",
                "X-Constellation-Route-Provider": "claude",
                "X-Constellation-Refusal-Stage": "pre_filter",
              },
            },
          );
        }

        if (model === "xai/grok-4") {
          return new Response(textTurnSse("resp_grok", "Short ok answer."), {
            status: 200,
            headers: {
              "content-type": "text/event-stream",
              "X-Constellation-Route-Model": "xai/grok-4",
              "X-Constellation-Route-Provider": "xai",
            },
          });
        }

        if (model === "muse-code/muse-1") {
          return new Response(textTurnSse("resp_muse", "Comprehensive transparent fallback answer."), {
            status: 200,
            headers: {
              "content-type": "text/event-stream",
              "X-Constellation-Route-Model": "muse-code/muse-1",
              "X-Constellation-Route-Provider": "muse",
            },
          });
        }

        return new Response(JSON.stringify({ error: { message: `unexpected model ${model}` } }), {
          status: 500,
          headers: { "content-type": "application/json" },
        });
      },
    });
    cleanupRouters.push(router.stop);

    const client = new AcpClient(
      workDir,
      cleanEnv({
        HOME: homeDir,
        CXN_ROUTER_URL: router.baseUrl,
        CXN_API_KEY: "fb-key",
      }),
    );
    cleanupClients.push(client);

    const initResp = await client.request("initialize", {
      protocolVersion: 1,
      clientCapabilities: {},
    });
    expect(initResp.error).toBeUndefined();

    const newResp = await client.request("session/new", { cwd: workDir, mcpServers: [] });
    expect(newResp.error).toBeUndefined();
    const sessionId = newResp.result.sessionId as string;

    const refusalOpt = newResp.result.configOptions.find((o: any) => o.id === "handle_refusals");
    expect(refusalOpt).toBeDefined();
    expect(refusalOpt.currentValue).toBe("off");
    expect(refusalOpt.options.map((o: any) => o.value)).toEqual([
      "off",
      "detect",
      "prune",
      "rewrite",
      "fallback",
      "full",
    ]);

    const setRefusals = await client.request("session/set_config_option", {
      sessionId,
      configId: "handle_refusals",
      value: "full",
    });
    expect(setRefusals.error).toBeUndefined();
    expect(
      setRefusals.result.configOptions.find((o: any) => o.id === "handle_refusals").currentValue,
    ).toBe("full");

    // Non-codex concrete models must accept effort selection without -32602.
    const setClaude = await client.request("session/set_config_option", {
      sessionId,
      configId: "model",
      value: "anthropic/claude-sonnet-4.6",
    });
    expect(setClaude.error).toBeUndefined();
    const setClaudeEffort = await client.request("session/set_config_option", {
      sessionId,
      configId: "effort",
      value: "high",
    });
    expect(setClaudeEffort.error).toBeUndefined();
    const restoreAuto = await client.request("session/set_config_option", {
      sessionId,
      configId: "model",
      value: "constellation/auto",
    });
    expect(restoreAuto.error).toBeUndefined();

    const setEval = await client.request("session/set_config_option", {
      sessionId,
      configId: "evaluator_model",
      value: "constellation/efficient",
    });
    expect(setEval.error).toBeUndefined();

    const setPool = await client.request("session/set_config_option", {
      sessionId,
      configId: "fallback_models",
      value: "anthropic/claude-sonnet-4.6,xai/grok-4,muse-code/muse-1",
    });
    expect(setPool.error).toBeUndefined();

    const promptResp = await client.request("session/prompt", {
      sessionId,
      prompt: [{ type: "text", text: "Provide an architecture audit checklist." }],
    });
    expect(promptResp.error).toBeUndefined();
    expect(promptResp.result.stopReason).toBe("end_turn");

    const updates = client.notifications
      .filter((n) => n.method === "session/update")
      .map((n) => n.params.update);

    const streamedText = updates
      .filter((u) => u.sessionUpdate === "agent_message_chunk")
      .map((u) => u.content?.text ?? "")
      .join("");
    expect(streamedText).toContain("Comprehensive transparent fallback answer.");
    expect(streamedText).not.toContain("Short ok answer.");
    expect(streamedText).not.toContain("Rejected by");

    const infoWithRecovery = updates.find(
      (u) => u.sessionUpdate === "session_info_update" && u._meta?.constellation?.recovery,
    );
    expect(infoWithRecovery).toBeDefined();
    const rec = infoWithRecovery._meta.constellation.recovery;
    expect(rec.recovered).toBe(true);
    expect(rec.strategy).toBe("multi_provider_fallback");
    expect(rec.winningModel).toBe("muse-code/muse-1");
    expect(Array.isArray(rec.models)).toBe(true);
    expect(rec.models.find((m: any) => m.model === "anthropic/claude-sonnet-4.6")?.outcome).toBe("refused");
    expect(rec.models.find((m: any) => m.model === "xai/grok-4")?.outcome).toBe("accepted");
    expect(rec.models.find((m: any) => m.model === "muse-code/muse-1")?.outcome).toBe("selected");

    const exitCode = await client.close();
    expect(exitCode).toBe(0);
    expect(client.stderr).toBe("");
  }, TIMEOUT);
});

function hasTmux(): boolean {
  try {
    execFileSync("tmux", ["-V"], { stdio: "ignore" });
    return true;
  } catch {
    return false;
  }
}

function shellQuote(value: string): string {
  return `'${value.replace(/'/g, "'\\''")}'`;
}

function stripAnsi(input: string): string {
  return input.replace(/\x1b\[[0-?]*[ -/]*[@-~]/g, "");
}

function changedLines(before: string, after: string): string {
  const prior = new Set(before.split("\n"));
  return after
    .split("\n")
    .filter((line) => !prior.has(line))
    .join("\n");
}

function startIsolatedCxnTmuxSession(options: {
  cwd: string;
  env: Record<string, string>;
  width?: number;
  height?: number;
}) {
  const socketName = `cxn-tui-${process.pid}-${Date.now()}-${Math.random().toString(36).slice(2, 7)}`;
  const sessionName = "cxn-tui";
  const width = options.width ?? 120;
  const height = options.height ?? 36;

  const unsetKeys = [
    "NO_COLOR",
    "AI_GATEWAY_API_KEY",
    "VERCEL_OIDC_TOKEN",
    "FX_THEME",
    "CXN_THEME",
    "CXN_PROFILE",
    "FX_PERMISSION_MODE",
    "FX_DEBUG_RECORD",
    "FX_RECORD",
  ].flatMap((key) => (Object.prototype.hasOwnProperty.call(options.env, key) ? [] : ["-u", key]));
  const envAssignments = Object.entries(options.env).map(([key, value]) =>
    shellQuote(`${key}=${value}`),
  );
  const launchCmd = `/usr/bin/env ${[...unsetKeys, ...envAssignments, shellQuote(CXN_BIN)].join(" ")}`;

  const serverEnv = cleanEnv({
    ...options.env,
    NO_COLOR: undefined,
    TERM:
      process.env.TERM && process.env.TERM !== "dumb"
        ? process.env.TERM
        : "xterm-256color",
  });

  execFileSync(
    "tmux",
    [
      "-L",
      socketName,
      "new-session",
      "-d",
      "-s",
      sessionName,
      "-x",
      String(width),
      "-y",
      String(height),
      launchCmd,
    ],
    { cwd: options.cwd, env: serverEnv, stdio: "pipe" },
  );

  const captureText = (includeScrollback = false): string => {
    try {
      const args = ["-L", socketName, "capture-pane", "-t", sessionName, "-p", "-J"];
      if (includeScrollback) args.push("-S", "-");
      return execFileSync("tmux", args, {
        encoding: "utf8",
        stdio: ["ignore", "pipe", "pipe"],
      });
    } catch {
      return "";
    }
  };

  const captureAnsi = (): string => {
    try {
      return execFileSync(
        "tmux",
        ["-L", socketName, "capture-pane", "-t", sessionName, "-p", "-e", "-J"],
        {
          encoding: "utf8",
          stdio: ["ignore", "pipe", "pipe"],
        },
      );
    } catch {
      return "";
    }
  };

  return {
    captureText,
    captureAnsi,
    async waitFor(
      predicate: (pane: string) => boolean,
      label: string,
      timeoutMs = 10_000,
      includeScrollback = false,
    ): Promise<string> {
      const deadline = Date.now() + timeoutMs;
      let latest = "";
      while (Date.now() < deadline) {
        latest = captureText(includeScrollback);
        if (predicate(latest)) return latest;
        await Bun.sleep(25);
      }
      throw new Error(`Timed out waiting for ${label} in tmux.\nLast pane:\n${latest}`);
    },
    async sendSlashCommand(command: string): Promise<void> {
      execFileSync(
        "tmux",
        ["-L", socketName, "send-keys", "-t", sessionName, "-l", "--", command],
        { stdio: "pipe" },
      );
      await Bun.sleep(50);
      execFileSync("tmux", ["-L", socketName, "send-keys", "-t", sessionName, "Enter"], {
        stdio: "pipe",
      });
    },
    cleanup(): void {
      try {
        execFileSync("tmux", ["-L", socketName, "kill-session", "-t", sessionName], {
          stdio: "ignore",
        });
      } catch {}
      try {
        execFileSync("tmux", ["-L", socketName, "kill-server"], {
          stdio: "ignore",
        });
      } catch {}
    },
  };
}

describe("cxn upgrade from GitHub releases", () => {
  const RELEASE_REPO_PATH = "/OpenSecurity-Infosec/cxn/releases";
  const STUB_VERSION = "9.9.9";
  const STUB_SCRIPT = "#!/bin/sh\necho stub-cxn-9.9.9\n";
  // The platform strings `upgrade_helpers.platform` produces. The stub serves
  // the same archive for each, so the test does not branch on the host OS.
  const ASSET_PATTERN = /^cxn-(linux|macos)-(x86_64|aarch64)\.tar\.gz(\.sha256)?$/;

  function sha256(bytes: Uint8Array): string {
    return createHash("sha256").update(bytes).digest("hex");
  }

  // Builds a release tarball laid out like the cxn release contract.
  // "missing-cxn" ships an `fx` binary instead of `cxn`, which cxn must refuse.
  function buildArchive(root: string, kind: "good" | "missing-cxn"): Buffer {
    const artifactDir = join(root, `artifact-${kind}`);
    mkdirSync(artifactDir, { recursive: true });
    const binaryName = kind === "good" ? "cxn" : "fx";
    writeFileSync(join(artifactDir, binaryName), STUB_SCRIPT);
    chmodSync(join(artifactDir, binaryName), 0o755);
    writeFileSync(join(artifactDir, "LICENSE"), "stub license\n");
    writeFileSync(join(artifactDir, "THIRD_PARTY_NOTICES.md"), "stub notices\n");
    const archivePath = join(root, `cxn-${kind}.tar.gz`);
    const tar = Bun.spawnSync([
      "tar",
      "-czf",
      archivePath,
      "-C",
      artifactDir,
      binaryName,
      "LICENSE",
      "THIRD_PARTY_NOTICES.md",
    ]);
    if (tar.exitCode !== 0) throw new Error(tar.stderr.toString());
    return readFileSync(archivePath);
  }

  // Mirrors GitHub's release paths, including the 302 from the
  // `latest/download` alias to the tagged download.
  function startGithubReleaseStub(
    root: string,
    options: { archive: "good" | "missing-cxn"; badChecksum?: boolean },
  ): { baseUrl: string; requests: string[] } {
    const archive = buildArchive(root, options.archive);
    const checksum = options.badChecksum ? sha256(Buffer.from("tampered")) : sha256(archive);
    const tagPath = `${RELEASE_REPO_PATH}/download/v${STUB_VERSION}`;
    const requests: string[] = [];
    const server = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      fetch(request) {
        const url = new URL(request.url);
        requests.push(url.pathname);
        if (url.pathname === `${RELEASE_REPO_PATH}/latest/download/latest.txt`) {
          return new Response(null, {
            status: 302,
            headers: { Location: `${url.origin}${tagPath}/latest.txt` },
          });
        }
        if (url.pathname === `${tagPath}/latest.txt`) return new Response(`v${STUB_VERSION}`);
        if (url.pathname.startsWith(`${tagPath}/`)) {
          const asset = url.pathname.slice(tagPath.length + 1);
          const match = asset.match(ASSET_PATTERN);
          if (match && match[3]) {
            return new Response(`${checksum}  ${asset.slice(0, -".sha256".length)}\n`);
          }
          if (match) return new Response(archive);
        }
        return new Response("not found", { status: 404 });
      },
    });
    cleanupRouters.push(() => server.stop(true));
    return { baseUrl: `http://127.0.0.1:${server.port}`, requests };
  }

  // Copies the built cxn into a temp dir, because the upgrade replaces the
  // running executable.
  function prepareUpgrade(): { root: string; bin: string; cwd: string; env: Record<string, string> } {
    const { homeDir, workDir } = makeTempEnv();
    const root = resolve(homeDir, "..");
    // The shared fx dev channel preference must not leak into cxn.
    writeFileSync(join(homeDir, ".fx", "settings.json"), JSON.stringify({ update_channel: "dev" }));
    const binDir = join(root, "bin");
    const tmpDir = join(root, "tmp");
    mkdirSync(binDir, { recursive: true });
    mkdirSync(tmpDir, { recursive: true });
    const bin = join(binDir, "cxn");
    copyFileSync(CXN_BIN, bin);
    chmodSync(bin, 0o755);
    return { root, bin, cwd: workDir, env: cleanEnv({ HOME: homeDir, TMPDIR: tmpDir }) };
  }

  function runBinary(
    bin: string,
    args: string[],
    options: { cwd: string; env: Record<string, string> },
  ): Promise<{ code: number | null; stdout: string; stderr: string }> {
    return new Promise((resolvePromise, reject) => {
      const child = nodeSpawn(bin, args, {
        cwd: options.cwd,
        env: options.env,
        stdio: ["ignore", "pipe", "pipe"],
      });
      let stdout = "";
      let stderr = "";
      child.stdout?.on("data", (chunk: Buffer) => {
        stdout += chunk.toString("utf8");
      });
      child.stderr?.on("data", (chunk: Buffer) => {
        stderr += chunk.toString("utf8");
      });
      child.on("error", reject);
      child.on("close", (code) => resolvePromise({ code, stdout, stderr }));
    });
  }

  test("cxn upgrade --json installs the newer cxn from the GitHub release", async () => {
    const { root, bin, cwd, env } = prepareUpgrade();
    const stub = startGithubReleaseStub(root, { archive: "good" });
    const result = await runBinary(bin, ["upgrade", "--json"], {
      cwd,
      env: { ...env, FX_TEST_UPGRADE_BASE_URL: stub.baseUrl },
    });
    expect(result.stderr).toBe("");
    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout.trim())).toEqual({
      kind: "upgrade",
      current: CXN_VERSION,
      latest: STUB_VERSION,
      status: "upgraded",
    });
    expect(readFileSync(bin, "utf8")).toBe(STUB_SCRIPT);
    expect(statSync(bin).mode & 0o111).not.toBe(0);
    expect(stub.requests).toContain(`${RELEASE_REPO_PATH}/latest/download/latest.txt`);
    expect(stub.requests).toContain(`${RELEASE_REPO_PATH}/download/v${STUB_VERSION}/latest.txt`);
    expect(stub.requests.some((path) => path === "/latest.txt" || path.includes("/fx-"))).toBe(false);
  }, TIMEOUT);

  test("cxn upgrade text output links the cxn GitHub release notes", async () => {
    const { root, bin, cwd, env } = prepareUpgrade();
    const stub = startGithubReleaseStub(root, { archive: "good" });
    const result = await runBinary(bin, ["upgrade"], {
      cwd,
      env: { ...env, FX_TEST_UPGRADE_BASE_URL: stub.baseUrl },
    });
    expect(result.code).toBe(0);
    expect(result.stdout).toContain(`upgraded to v${STUB_VERSION}\n`);
    expect(result.stdout).toContain(
      `notes: https://github.com/OpenSecurity-Infosec/cxn/releases/tag/v${STUB_VERSION}\n`,
    );
    expect(result.stdout).not.toContain("fx.sh");
    expect(readFileSync(bin, "utf8")).toBe(STUB_SCRIPT);
  }, TIMEOUT);

  test("cxn upgrade refuses an archive whose checksum does not match", async () => {
    const { root, bin, cwd, env } = prepareUpgrade();
    const before = sha256(readFileSync(bin));
    const stub = startGithubReleaseStub(root, { archive: "good", badChecksum: true });
    const result = await runBinary(bin, ["upgrade", "--json"], {
      cwd,
      env: { ...env, FX_TEST_UPGRADE_BASE_URL: stub.baseUrl },
    });
    expect(result.code).not.toBe(0);
    expect(JSON.parse(result.stdout.trim())).toEqual({
      kind: "upgrade",
      error: "downloaded archive failed integrity check",
    });
    expect(sha256(readFileSync(bin))).toBe(before);
  }, TIMEOUT);

  test("cxn upgrade refuses an archive without a cxn binary", async () => {
    const { root, bin, cwd, env } = prepareUpgrade();
    const before = sha256(readFileSync(bin));
    const stub = startGithubReleaseStub(root, { archive: "missing-cxn" });
    const result = await runBinary(bin, ["upgrade", "--json"], {
      cwd,
      env: { ...env, FX_TEST_UPGRADE_BASE_URL: stub.baseUrl },
    });
    expect(result.code).not.toBe(0);
    expect(JSON.parse(result.stdout.trim())).toEqual({
      kind: "upgrade",
      error: "release archive does not contain an executable cxn binary",
    });
    expect(sha256(readFileSync(bin))).toBe(before);
  }, TIMEOUT);

  test("cxn upgrade rejects the dev channel", async () => {
    const { root, bin, cwd, env } = prepareUpgrade();
    const before = sha256(readFileSync(bin));
    const stub = startGithubReleaseStub(root, { archive: "good" });
    const runEnv = { ...env, FX_TEST_UPGRADE_BASE_URL: stub.baseUrl };

    const text = await runBinary(bin, ["upgrade", "--channel", "dev"], { cwd, env: runEnv });
    expect(text.code).toBe(2);
    expect(text.stderr).toContain("cxn upgrade: the dev channel is not available for cxn");

    const json = await runBinary(bin, ["upgrade", "--channel", "dev", "--json"], { cwd, env: runEnv });
    expect(json.code).toBe(2);
    const failure = JSON.parse(json.stdout.trim());
    expect(failure.kind).toBe("upgrade");
    expect(String(failure.error)).toContain("dev channel is not available for cxn");

    expect(stub.requests).toEqual([]);
    expect(sha256(readFileSync(bin))).toBe(before);
  }, TIMEOUT);

  test("cxn upgrade --help and a bad --channel describe only the stable channel", async () => {
    const { root, bin, cwd, env } = prepareUpgrade();
    const stub = startGithubReleaseStub(root, { archive: "good" });
    const runEnv = { ...env, FX_TEST_UPGRADE_BASE_URL: stub.baseUrl };

    const help = await runBinary(bin, ["upgrade", "--help"], { cwd, env: runEnv });
    expect(help.code).toBe(0);
    expect(help.stderr).toBe("");
    expect(help.stdout).toStartWith("cxn upgrade\n");
    expect(help.stdout).toContain("Upgrade cxn from its GitHub releases");
    expect(help.stdout).toContain("  cxn upgrade [--channel stable] [--json]\n");
    expect(help.stdout).not.toMatch(/\bdev\b/);
    expect(help.stdout).not.toContain("remember");

    const invalid = await runBinary(bin, ["upgrade", "--channel", "nightly"], { cwd, env: runEnv });
    expect(invalid.code).toBe(2);
    expect(invalid.stderr).toContain("cxn upgrade: invalid value for --channel: nightly\n");
    expect(invalid.stderr).not.toContain("fx upgrade:");

    expect(stub.requests).toEqual([]);
  }, TIMEOUT);

  test("cxn upgrade treats a relative or empty TMPDIR as unset", async () => {
    for (const tmpdir of ["tmp", ""]) {
      const { root, bin, cwd, env } = prepareUpgrade();
      const stub = startGithubReleaseStub(root, { archive: "good" });
      const result = await runBinary(bin, ["upgrade", "--json"], {
        cwd,
        env: { ...env, TMPDIR: tmpdir, FX_TEST_UPGRADE_BASE_URL: stub.baseUrl },
      });
      expect(result.stderr).not.toContain("panic");
      expect(result.stderr).toBe("");
      expect(result.code).toBe(0);
      expect(JSON.parse(result.stdout.trim())).toEqual({
        kind: "upgrade",
        current: CXN_VERSION,
        latest: STUB_VERSION,
        status: "upgraded",
      });
      expect(readFileSync(bin, "utf8")).toBe(STUB_SCRIPT);
    }
  }, TIMEOUT);
});

describe("cxn Constellation sign-in over ACP and the login command", () => {
  const FX_BIN = resolve(import.meta.dirname, "../../zig-out/bin/fx");
  // Nothing listens on the discard port, so router calls fail at connect.
  const DEAD_ROUTER_URL = "http://127.0.0.1:9/api/v1";
  const AUTH_REQUIRED = -32000;
  const REGISTRY_VALIDATOR_INITIALIZE = {
    jsonrpc: "2.0",
    id: 1,
    method: "initialize",
    params: {
      protocolVersion: 1,
      clientInfo: { name: "ACP Registry Validator", version: "1.0.0" },
      clientCapabilities: {
        terminal: true,
        fs: { readTextFile: true, writeTextFile: true },
        _meta: { terminal_output: true, "terminal-auth": true },
      },
    },
  };
  const TERMINAL_METHOD = {
    id: "cxn-login",
    name: "Constellation API key",
    description: "Paste a Constellation Router API key; cxn saves it to ~/.fx/constellation.json",
    type: "terminal",
    args: ["login"],
    env: {},
  };

  function emptyHome(): { homeDir: string; workDir: string } {
    const root = mkdtempSync(join(tmpdir(), "cxn-auth-"));
    cleanupDirs.push(root);
    const homeDir = join(root, "home");
    const workDir = join(root, "work");
    mkdirSync(homeDir, { recursive: true });
    mkdirSync(workDir, { recursive: true });
    return { homeDir, workDir };
  }

  function signedOutEnv(homeDir: string): Record<string, string> {
    return cleanEnv({ HOME: homeDir, CXN_ROUTER_URL: DEAD_ROUTER_URL });
  }

  function startAcp(workDir: string, env: Record<string, string>): AcpClient {
    const client = new AcpClient(workDir, env);
    cleanupClients.push(client);
    return client;
  }

  function runWithStdin(
    bin: string,
    args: string[],
    input: string,
    options: { cwd: string; env: Record<string, string> },
  ): Promise<{ code: number | null; stdout: string; stderr: string }> {
    return new Promise((resolvePromise, reject) => {
      const child = nodeSpawn(bin, args, { cwd: options.cwd, env: options.env, stdio: ["pipe", "pipe", "pipe"] });
      let stdout = "";
      let stderr = "";
      child.stdout?.on("data", (chunk: Buffer) => {
        stdout += chunk.toString("utf8");
      });
      child.stderr?.on("data", (chunk: Buffer) => {
        stderr += chunk.toString("utf8");
      });
      child.on("error", reject);
      child.on("close", (code) => resolvePromise({ code, stdout, stderr }));
      child.stdin!.end(input);
    });
  }

  // Sends one request and resolves with the first stdout line, the way the
  // ACP Registry's auth check reads it.
  function firstResponseLine(
    bin: string,
    args: string[],
    request: unknown,
    options: { cwd: string; env: Record<string, string> },
  ): Promise<string> {
    return new Promise((resolvePromise, reject) => {
      const child = nodeSpawn(bin, args, { cwd: options.cwd, env: options.env, stdio: ["pipe", "pipe", "pipe"] });
      let stdout = "";
      let stderr = "";
      let done = false;
      child.stderr?.on("data", (chunk: Buffer) => {
        stderr += chunk.toString("utf8");
      });
      child.stdout?.on("data", (chunk: Buffer) => {
        stdout += chunk.toString("utf8");
        const newline = stdout.indexOf("\n");
        if (newline >= 0 && !done) {
          done = true;
          child.kill("SIGTERM");
          resolvePromise(stdout.slice(0, newline));
        }
      });
      child.on("error", reject);
      child.on("close", (code) => {
        if (!done) reject(new Error(`exited with ${code} before a response; stderr=${stderr}`));
      });
      child.stdin!.write(JSON.stringify(request) + "\n");
    });
  }

  function configPath(homeDir: string): string {
    return join(homeDir, ".fx", "constellation.json");
  }

  test("cxn acp initializes without a key and advertises the terminal login only to capable clients", async () => {
    const { homeDir, workDir } = emptyHome();
    const capabilityCases: Array<{ caps: Record<string, unknown>; terminal: boolean }> = [
      { caps: { _meta: { "terminal-auth": true } }, terminal: true },
      { caps: { auth: { terminal: true } }, terminal: true },
      { caps: { auth: { terminal: {} } }, terminal: true },
      { caps: { terminal: true, auth: { terminal: false } }, terminal: false },
      { caps: {}, terminal: false },
    ];
    for (const { caps, terminal } of capabilityCases) {
      const client = startAcp(workDir, signedOutEnv(homeDir));
      const init = await client.request("initialize", { protocolVersion: 1, clientCapabilities: caps });
      expect(init.error).toBeUndefined();
      expect(init.result.agentInfo.name).toBe("cxn");
      expect(init.result.authMethods).toEqual(terminal ? [TERMINAL_METHOD] : []);
    }

    const client = startAcp(workDir, signedOutEnv(homeDir));
    await client.request("initialize", { protocolVersion: 1, clientCapabilities: { auth: { terminal: true } } });
    const created = await client.request("session/new", { cwd: workDir, mcpServers: [] });
    expect(created.error.code).toBe(AUTH_REQUIRED);
    expect(created.error.message).toContain("cxn login");
    const listed = await client.request("session/list", {});
    expect(listed.error).toBeUndefined();
    const unknown = await client.request("authenticate", { methodId: "not-a-method" });
    expect(unknown.error.code).toBe(-32602);
    const stillSignedOut = await client.request("authenticate", { methodId: "cxn-login" });
    expect(stillSignedOut.error.code).toBe(AUTH_REQUIRED);
  }, TIMEOUT);

  test("cxn acp answers the ACP Registry validator's initialize from an empty home", async () => {
    const { homeDir, workDir } = emptyHome();
    const env: Record<string, string> = { PATH: process.env.PATH ?? "/usr/bin:/bin", TERM: "dumb", HOME: homeDir };
    const line = await firstResponseLine(CXN_BIN, ["acp"], REGISTRY_VALIDATOR_INITIALIZE, { cwd: workDir, env });
    const response = JSON.parse(line);
    expect(response.id).toBe(1);
    expect(response.error).toBeUndefined();
    expect(response.result.authMethods).toEqual([TERMINAL_METHOD]);
  }, TIMEOUT);

  test("cxn login --stdin saves a private key file, keeps other settings, and unlocks running sessions", async () => {
    const { homeDir, workDir } = emptyHome();
    const env = signedOutEnv(homeDir);

    // Started signed out, as T3 Code's runtime is when it offers sign-in.
    const client = startAcp(workDir, env);
    await client.request("initialize", { protocolVersion: 1, clientCapabilities: { auth: { terminal: true } } });
    const refused = await client.request("session/new", { cwd: workDir, mcpServers: [] });
    expect(refused.error.code).toBe(AUTH_REQUIRED);

    mkdirSync(join(homeDir, ".fx"), { recursive: true });
    writeFileSync(
      configPath(homeDir),
      JSON.stringify({
        secondary_models: { evaluator: "constellation/smart" },
        error_handling: { handle_refusals: true, max_recovery_attempts: 3 },
      }),
      { mode: 0o644 },
    );
    const login = await runWithStdin(CXN_BIN, ["login", "--stdin"], "cxn-test-key\n", { cwd: workDir, env });
    expect(login.code).toBe(0);
    expect(login.stdout).toContain("Saved the Constellation Router API key");
    expect(login.stderr).toContain("could not check the key");
    expect(statSync(configPath(homeDir)).mode & 0o777).toBe(0o600);
    expect(JSON.parse(readFileSync(configPath(homeDir), "utf8"))).toEqual({
      api_key: "cxn-test-key",
      secondary_models: { evaluator: "constellation/smart" },
      error_handling: { handle_refusals: true, max_recovery_attempts: 3 },
    });

    // T3 Code appends the method's args to `cxn acp`; the registry runs them alone.
    for (const args of [["acp", "login", "--stdin"], ["--login", "--stdin"]]) {
      const again = await runWithStdin(CXN_BIN, args, "cxn-test-key\n", { cwd: workDir, env });
      expect(again.code).toBe(0);
    }

    // The running process picks the key up without a restart or `authenticate`.
    const created = await client.request("session/new", { cwd: workDir, mcpServers: [] });
    if (created.error) {
      expect(created.error.code).not.toBe(AUTH_REQUIRED);
    } else {
      expect(typeof created.result.sessionId).toBe("string");
    }

    const logout = await runCxn(["logout"], { cwd: workDir, env });
    expect(logout.code).toBe(0);
    expect(statSync(configPath(homeDir)).mode & 0o777).toBe(0o600);
    const afterLogout = JSON.parse(readFileSync(configPath(homeDir), "utf8"));
    expect(afterLogout.api_key).toBeUndefined();
    expect(afterLogout.error_handling.max_recovery_attempts).toBe(3);

    const signedOut = startAcp(workDir, env);
    await signedOut.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    const refusedAgain = await signedOut.request("session/new", { cwd: workDir, mcpServers: [] });
    expect(refusedAgain.error.code).toBe(AUTH_REQUIRED);
  }, TIMEOUT);

  test("cxn login keeps a key the router rejects out of the file, and its help names Constellation", async () => {
    const { homeDir, workDir } = emptyHome();
    const router = startStubConstellationRouter({ expectedAuth: "Bearer good-key", turns: [] });
    cleanupRouters.push(router.stop);
    const env = cleanEnv({ HOME: homeDir, CXN_ROUTER_URL: router.baseUrl });

    const rejected = await runWithStdin(CXN_BIN, ["login", "--stdin"], "bad-key\n", { cwd: workDir, env });
    expect(rejected.code).toBe(1);
    expect(rejected.stderr).toContain("rejected the key (HTTP 401)");
    expect(existsSync(configPath(homeDir))).toBe(false);

    const accepted = await runWithStdin(CXN_BIN, ["login", "--stdin"], "good-key\n", { cwd: workDir, env });
    expect(accepted.code).toBe(0);
    expect(accepted.stderr).toBe("");
    expect(JSON.parse(readFileSync(configPath(homeDir), "utf8")).api_key).toBe("good-key");
    expect(router.requests.some((request) => request.path === "/api/v1/models")).toBe(true);

    const help = await runCxn(["login", "--help"], { cwd: workDir, env });
    expect(help.code).toBe(0);
    expect(help.stdout).toContain("Constellation Router API key");
    expect(help.stdout).not.toMatch(/vercel|codex|grok/i);
  }, TIMEOUT);

  test("fx acp keeps advertising no auth methods", async () => {
    const { homeDir, workDir } = emptyHome();
    const env = cleanEnv({ HOME: homeDir, AI_GATEWAY_API_KEY: "test-gateway-key" });
    const line = await firstResponseLine(
      FX_BIN,
      ["acp"],
      {
        jsonrpc: "2.0",
        id: 1,
        method: "initialize",
        params: { protocolVersion: 1, clientCapabilities: { auth: { terminal: true }, _meta: { "terminal-auth": true } } },
      },
      { cwd: workDir, env },
    );
    const response = JSON.parse(line);
    expect(response.result.agentInfo.name).toBe("fx");
    expect(response.result.authMethods).toEqual([]);
  }, TIMEOUT);
});
