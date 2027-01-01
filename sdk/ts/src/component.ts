// Niffler component SDK (TypeScript / Node.js).
//
// Mirrors sdk/go/component.go 1:1 — the envelope (docs/WIRE.md) is the
// artifact; SDKs follow. The Go port serializes nats.go callbacks with a
// mutex; this port serializes handlers through a promise chain (the Nim
// SDK's single-threaded poll loop is the model). Teardown = exit; the OS
// is the disposer.
//
// Surface:
//   import sdk from "niffler-sdk";
//   const comp = sdk.newComponent("greet", "0.1.0");
//   comp.tool("greet", {
//     type: "object",
//     description: "Greet someone",
//     properties: { name: { type: "string", description: "the name" } },
//     required: ["name"],
//   }, (c, args) => {
//     const name = (args as any).name ?? "world";
//     return { greeting: `Hello, ${name}` };
//   });
//   comp.run();

import * as path from "path";
import { AsyncLocalStorage } from "node:async_hooks";
import { connect, NatsConnection, Subscription, StringCodec } from "nats";
import { decode, encode, newId } from "./envelope";
import type { Envelope, EnvelopeKind } from "./envelope";
import { loadDotEnv } from "./dotenv";
import { coreRoot, harnessRoot, readDiscoveryUrl } from "./wire";

export * from "./envelope";

const sc = StringCodec();

export type ToolHandler = (
  c: Component,
  args: unknown
) => unknown | Promise<unknown>;

export type EventHandler = (
  c: Component,
  subject: string,
  payload: unknown
) => void | Promise<void>;

/** Raw wire tap: receives the full envelope bytes for every matching
 *  subject (all kinds: call/result/event/error), for bus observation. */
export type TapHandler = (
  c: Component,
  subject: string,
  data: Uint8Array
) => void | Promise<void>;

export interface Tool {
  name: string;
  schema: Record<string, unknown>;
  handler: ToolHandler;
}

interface EventBinding {
  pattern: string;
  handler: EventHandler;
}

interface TapBinding {
  pattern: string;
  handler: TapHandler;
}

export class Component {
  name: string;
  version: string;
  /** One sentence: what this component is for (travels in reg.publish). */
  description: string;

  nc: NatsConnection | null = null;
  private tools: Tool[] = [];
  private events: EventBinding[] = [];
  private taps: TapBinding[] = [];
  private drainHandlers: ((c: Component) => void)[] = [];
  private subs: Subscription[] = [];
  /** Serializes handlers (mirrors the Nim SDK's single thread). */
  private chain: Promise<unknown> = Promise.resolve();
  private idleEveryMs = 0;
  private idleHandler: ((c: Component) => void | Promise<void>) | null = null;
  private idleTimer: ReturnType<typeof setInterval> | null = null;
  private handlerContext = new AsyncLocalStorage<boolean>();
  private closing: Promise<void> | null = null;
  private closeRequested = false;
  private stopRun: (() => void) | null = null;
  /** Re-attach hook (parity with Nim onReattached / Go OnReattached). */
  private reattachedHandlers: ((c: Component) => void | Promise<void>)[] = [];
  private healthTimer: ReturnType<typeof setInterval> | null = null;
  /** When the connection first started failing, in epoch ms (0 = healthy). */
  private unhealthySince = 0;
  private reattaching = false;

  constructor(name: string, version: string, description = "") {
    this.name = name;
    this.version = version;
    this.description = description;
  }

  /** Register a tool. Chainable: newComponent().tool(...).tool(...).run() */
  tool(
    name: string,
    schema: Record<string, unknown>,
    handler: ToolHandler
  ): Component {
    this.tools.push({ name, schema, handler });
    return this;
  }

  /** Subscribe to an event pattern (exact subject, ">" or "foo.>"). */
  on(pattern: string, handler: EventHandler): Component {
    this.events.push({ pattern, handler });
    return this;
  }

  /** Subscribe a raw wire tap (see TapHandler). Joins the serialized
   *  handler stream; sees all envelope kinds, incl. this component's calls. */
  tap(pattern: string, handler: TapHandler): Component {
    this.taps.push({ pattern, handler });
    return this;
  }

  /** Register a cleanup callback (e.g. close a database) invoked when the
   *  component receives ev.sys.drain — its authorized orderly shutdown
   *  event. Chainable like tool/on/tap. Mirrors the Nim SDK's onDrain. */
  onDrain(handler: (c: Component) => void): Component {
    this.drainHandlers.push(handler);
    return this;
  }

  /** Publish a fire-and-forget event. */
  emit(subject: string, payload: unknown): void {
    const env: Envelope = { v: 1, id: newId(), kind: "event", payload };
    this.nc?.publish(subject, sc.encode(encode(env)));
  }

  /** Publish any pre-built envelope to any subject. */
  publishEnvelope(subject: string, env: Envelope): void {
    this.nc?.publish(subject, sc.encode(encode(env)));
  }

  /** Request/reply with a pre-built envelope on an arbitrary subject;
   *  returns the full reply envelope (result or error). */
  async requestEnvelope(
    subject: string,
    env: Envelope,
    timeoutMs: number = 5000
  ): Promise<Envelope> {
    const msg = await this.nc!.request(subject, sc.encode(encode(env)), {
      timeout: timeoutMs,
    });
    const reply = decode(sc.decode(msg.data));
    if (reply.id !== env.id) {
      throw new Error(`request ${subject}: reply id mismatch`);
    }
    if (reply.kind !== "result" && reply.kind !== "error") {
      throw new Error(`request ${subject}: expected result or error envelope`);
    }
    return reply;
  }

  /** Structured log to ev.log.<name>: {component, level, msg, ctx, at}. */
  log(level: string, msg: string, ctx?: unknown): void {
    if (!shouldLog(level, process.env.NIF_LOG_LEVEL ?? "info")) return;
    const payload: Record<string, unknown> = {
      component: this.name,
      level,
      msg,
      at: Date.now() / 1000,
    };
    if (ctx !== undefined) payload.ctx = ctx;
    this.emit("ev.log." + this.name, payload);
  }

  /** Subscribe to a side-channel pattern; handlers run unserialized. */
  subscribe(
    pattern: string,
    handler: (subject: string, payload: unknown) => void
  ): () => void {
    const sub = this.nc!.subscribe(pattern);
    sub.callback = (err, msg) => {
      if (err) return;
      const env = decode(sc.decode(msg.data));
      handler(msg.subject, env.payload);
    };
    this.subs.push(sub);
    return () => {
      void sub.unsubscribe();
    };
  }

  /** Call a tool on another component (request/reply over the bus). */
  async request(
    component: string,
    tool: string,
    args: unknown,
    timeoutMs: number = 5000
  ): Promise<unknown> {
    const env: Envelope = {
      v: 1,
      id: newId(),
      kind: "call",
      tool,
      args,
      caller: this.name,
    };
    const subject = "svc." + component + ".call";
    const msg = await this.nc!.request(subject, sc.encode(encode(env)), {
      timeout: timeoutMs,
    });
    const resp = decode(sc.decode(msg.data));
    if (resp.id !== env.id) {
      throw new Error(`request ${subject}: reply id mismatch`);
    }
    if (resp.kind === "error") {
      throw new Error(resp.error?.message ?? "component error");
    }
    if (resp.kind !== "result") {
      throw new Error(`request ${subject}: expected result envelope`);
    }
    return resp.args;
  }

  /** request() plus the {ok, error} result convention: throws when the
   *  reply carries ok:false (its "error" field becomes the message), so
   *  callers stop writing ok-flag chains. Replies without an "ok" field
   *  pass through unchanged. */
  async requestOk(
    component: string,
    tool: string,
    args: unknown,
    timeoutMs: number = 5000
  ): Promise<unknown> {
    const result = (await this.request(component, tool, args, timeoutMs)) as {
      ok?: unknown;
      error?: unknown;
    };
    if (result && result.ok === false) {
      throw new Error(
        typeof result.error === "string" ? result.error : "tool call failed"
      );
    }
    return result;
  }

  /** Connect, announce registration and start serving calls. */
  async connect(): Promise<void> {
    loadDotEnv(path.join(harnessRoot(), ".env"));
    // A COMPONENT must not guess its bus: `?? "nats://127.0.0.1:4222"` (the
    // old shape here) landed a dev-root component on whatever harness owned
    // that port, where it answered a slice of that harness's queue-group
    // calls from its own database. See sdk/go/component.go dial() and
    // sdk/niffler/sdk.nim run() for the same guard.
    const url = process.env.NIF_NATS_URL ?? readDiscoveryUrl();
    if (!url) {
      throw new Error(
        this.name +
          ": no bus to connect to — NIF_NATS_URL is unset and " +
          harnessRoot() +
          "/var/nats-url is missing; refusing to guess a bus (a component " +
          "subscribes by queue group, so the wrong one silently answers " +
          "another harness's calls)"
      );
    }
    // Registering is not the danger — subscribing is: the call subject below
    // uses this component's name as its queue group, so connecting already
    // takes a share of this bus's calls. Refuse a bus whose core serves a
    // DIFFERENT root (positive proof only; no core yet is legitimate).
    {
      const mine = harnessRoot();
      const answered = mine ? await coreRoot(url) : "";
      if (answered && path.resolve(answered) !== path.resolve(mine)) {
        throw new Error(
          this.name +
            ": refusing bus " +
            url +
            ": the core there serves " +
            answered +
            ", not this root (" +
            mine +
            ") — a component subscribes to its component-name queue group, " +
            "so staying would answer ANOTHER harness's calls from this " +
            "root's database"
        );
      }
    }
    this.nc = await connect({
      servers: url,
      maxReconnectAttempts: -1,
      reconnectTimeWait: 1000,
    });
    this.closing = null;
    this.subscribeSurface();

    this.announce("reg.publish");
    console.log(
      `${this.name} v${this.version} online on ${url} (${this.tools.length} tools)`
    );
    // Idle work (registered before connect) starts with the connection and is
    // cleared by close().
    this.startIdle();
    this.startHealthWatch();
  }

  /**
   * Build every subscription this component needs on the CURRENT connection:
   * the queue-grouped call subject, the passive event bindings (including the
   * SDK-managed drain), and the raw wire taps. Extracted so a re-attach
   * rebuilds exactly what connect built — a second, hand-copied list would
   * drift and silently lose a surface after an outage.
   */
  private subscribeSurface(): void {
    if (!this.nc) return;
    // queue-grouped call subject: N replicas, one gets each call
    const callSub = this.nc.subscribe("svc." + this.name + ".call", {
      queue: this.name,
    });
    callSub.callback = (err, msg) => {
      if (err) return;
      this.enqueue(() => this.handleCall(msg.subject, msg.reply ?? "", msg.data));
    };
    this.subs.push(callSub);

    // passive event subscriptions + the SDK-managed drain subject
    this.events.push({
      pattern: "ev.sys.drain",
      handler: (c) => {
        for (const h of this.drainHandlers) {
          try {
            h(c);
          } catch (err) {
            console.error(`${this.name}: drain handler error:`, err);
          }
        }
        this.requestShutdown();
      },
    });
    for (const e of this.events) {
      const sub = this.nc.subscribe(e.pattern);
      sub.callback = (err, msg) => {
        if (err) return;
        this.enqueue(async () => {
          const env = decode(sc.decode(msg.data));
          await e.handler(this, msg.subject, env.payload);
        });
      };
      this.subs.push(sub);
    }

    // raw wire taps (serialized like events)
    for (const t of this.taps) {
      const sub = this.nc.subscribe(t.pattern);
      sub.callback = (err, msg) => {
        if (err) return;
        this.enqueue(async () => {
          await t.handler(this, msg.subject, msg.data);
        });
      };
      this.subs.push(sub);
    }
  }

  connected(): boolean {
    return this.nc !== null && !this.nc.isClosed();
  }

  /**
   * Register a hook run after a successful re-attach (parity with the Nim
   * SDK's `onReattached` and Go's `OnReattached`). A component that defers
   * its own announce (mcp-bridge) must re-publish its contract here; an
   * ordinary component needs nothing, because the SDK re-announces the tool
   * registration itself.
   */
  onReattached(handler: (c: Component) => void | Promise<void>): this {
    this.reattachedHandlers.push(handler);
    return this;
  }

  /**
   * Watch connection health so a bus outage past the client's own reconnect
   * budget does not leave this process alive but deaf (issue #98 — the last
   * SDK without this).
   *
   * nats.js `maxReconnectAttempts: -1` retries the SAME server forever, which
   * cannot recover a harness that restarted on a new port. A periodic flush
   * measures the truth: a timeout means the client may still recover it; a
   * failure persisting past `NIF_RECONNECT_GRACE_S` (default 180s, the same
   * knob as Nim and Go) triggers a re-attach.
   */
  private startHealthWatch(): void {
    if (this.healthTimer) return;
    this.healthTimer = setInterval(() => {
      void this.checkHealth();
    }, 2000);
    // Never hold the process open for the health watch alone.
    this.healthTimer.unref?.();
  }

  private stopHealthWatch(): void {
    if (this.healthTimer) {
      clearInterval(this.healthTimer);
      this.healthTimer = null;
    }
  }

  private graceMs(): number {
    const raw = Number(process.env.NIF_RECONNECT_GRACE_S ?? "180");
    return (Number.isFinite(raw) && raw > 0 ? raw : 180) * 1000;
  }

  private async checkHealth(): Promise<void> {
    const nc = this.nc;
    if (this.reattaching || this.closeRequested || nc === null) return;
    // A closed connection is the terminal case, not a health signal.
    if (nc.isClosed()) return;
    let healthy = true;
    try {
      await nc.flush();
    } catch {
      healthy = false;
    }
    if (healthy) {
      this.unhealthySince = 0;
      return;
    }
    if (this.unhealthySince === 0) {
      this.unhealthySince = Date.now();
      return;
    }
    if (Date.now() - this.unhealthySince >= this.graceMs()) {
      this.unhealthySince = 0;
      await this.reattach();
    }
  }

  /** Bus URLs to try, most likely first (mirrors the Nim/Go candidate order). */
  private reattachCandidates(): string[] {
    const out: string[] = [];
    const explicit = process.env.NIF_NATS_URL;
    if (explicit) out.push(explicit);
    const discovered = readDiscoveryUrl();
    if (discovered && !out.includes(discovered)) out.push(discovered);
    return out;
  }

  /**
   * Tear the dead connection down and re-attach: re-resolve the bus (a
   * restarted harness usually binds a NEW port, which the client's own
   * reconnect can never follow), redial, rebuild every subscription and
   * re-announce the registration — all without a process restart.
   */
  private async reattach(): Promise<void> {
    if (this.reattaching) return;
    this.reattaching = true;
    console.error(
      `${this.name}: bus connection lost beyond the reconnect budget — re-attaching`
    );
    try {
      for (const sub of this.subs) {
        try {
          sub.unsubscribe();
        } catch {
          /* the old connection is dying anyway */
        }
      }
      this.subs = [];
      try {
        await this.nc?.close();
      } catch {
        /* already gone */
      }
      this.nc = null;
      let backoffMs = 500;
      while (!this.closeRequested) {
        for (const url of this.reattachCandidates()) {
          try {
            const mine = harnessRoot();
            const answered = mine ? await coreRoot(url) : "";
            if (answered && path.resolve(answered) !== path.resolve(mine)) {
              // Same guard as connect(): never join another root's bus.
              continue;
            }
            this.nc = await connect({
              servers: url,
              maxReconnectAttempts: -1,
              reconnectTimeWait: 1000,
            });
            this.subscribeSurface();
            this.announce("reg.publish");
            console.error(
              `${this.name}: reattached to ${url} after the outage — resubscribed and re-announced`
            );
            for (const h of this.reattachedHandlers) {
              try {
                await h(this);
              } catch (err) {
                console.error(`${this.name}: reattached handler failed:`, err);
              }
            }
            return;
          } catch (err) {
            try {
              await this.nc?.close();
            } catch {
              /* ignore */
            }
            this.nc = null;
          }
        }
        await new Promise((r) => setTimeout(r, backoffMs));
        backoffMs = Math.min(backoffMs * 2, 5000);
      }
    } finally {
      this.reattaching = false;
    }
  }

  /** Announce departure, drain subscriptions, close the connection. */
  async close(): Promise<void> {
    if (this.handlerContext.getStore() === true) {
      this.closeRequested = true;
      return;
    }
    await this.beginClose();
  }

  private async beginClose(): Promise<void> {
    if (this.closing) {
      await this.closing;
      return;
    }
    if (!this.nc) return;
    const nc = this.nc;
    this.closing = (async () => {
      this.stopIdle();
      // Stop watching health BEFORE departing: a close is not an outage, and a
      // watcher firing during teardown would try to re-attach a component that
      // is deliberately going away.
      this.stopHealthWatch();
      this.announce("reg.depart");
      for (const s of this.subs) {
        await s.drain();
      }
      await this.chain;
      await nc.flush();
      await nc.close();
      if (this.nc === nc) this.nc = null;
    })();
    await this.closing;
  }

  /** Connect, serve until SIGTERM/SIGINT or ev.sys.drain, then exit 0. */
  async run(): Promise<void> {
    let resolveDone = () => {};
    const done = new Promise<void>((resolve) => {
      resolveDone = resolve;
    });
    const onSignal = () => resolveDone();
    this.stopRun = resolveDone;
    process.once("SIGTERM", onSignal);
    process.once("SIGINT", onSignal);
    try {
      await this.connect();
      await done;
    } finally {
      this.stopRun = null;
      process.removeListener("SIGTERM", onSignal);
      process.removeListener("SIGINT", onSignal);
    }
    await this.shutdown();
  }
  private async shutdown(): Promise<void> {
    if (!this.nc) return;
    await this.close();
  }

  private requestShutdown(): void {
    if (this.stopRun) {
      this.stopRun();
    } else {
      void this.shutdown();
    }
  }

  private announce(subject: string): void {
    const payload = {
      name: this.name,
      version: this.version,
      ...(this.description ? { description: this.description } : {}),
      pid: process.pid,
      tools: this.tools.map((t) => ({ name: t.name, schema: t.schema })),
      // The root this component serves: core refuses a registration from
      // another root (that process subscribed to its component-name queue
      // group on this bus and would answer a slice of THIS harness's calls
      // from a different database). See the reg.publish guard in
      // core/catalog.nim.
      root: harnessRoot(),
    };
    this.nc?.publish(subject, sc.encode(JSON.stringify(payload)));
  }

  /** Serialize handler execution (single logical thread). */
  private enqueue(fn: () => Promise<void>): void {
    this.chain = this.chain.then(async () => {
      try {
        await this.handlerContext.run(true, fn);
      } finally {
        if (this.closeRequested) {
          this.closeRequested = false;
          queueMicrotask(() => void this.beginClose());
        }
      }
    }).catch((err) => {
      console.error(`${this.name}: handler error:`, err);
    });
  }

  /**
   * Run `handler` every `intervalMs` while the component is running: the TS
   * SDK's counterpart of the Nim SDK's onIdle, for work that has no request to
   * ride on (reaping background children, health probes, cache refreshes —
   * components/processes uses it to notice a child's exit without anyone
   * polling).
   *
   * The handler is enqueued on the same promise chain as every other handler,
   * so it can never interleave with one (the serialization contract this port
   * is built on). It must not block for long: everything else waits behind it.
   * One handler per component; a second registration replaces the first. The
   * timer is started by connect() and cleared by close().
   */
  onIdle(
    intervalMs: number,
    handler: (c: Component) => void | Promise<void>,
  ): this {
    this.idleEveryMs = Math.max(intervalMs, 10);
    this.idleHandler = handler;
    return this;
  }

  private startIdle(): void {
    if (!this.idleHandler || this.idleTimer) return;
    this.idleTimer = setInterval(() => {
      const handler = this.idleHandler;
      if (!handler) return;
      this.enqueue(async () => {
        await handler(this);
      });
    }, this.idleEveryMs);
    // Never hold the process open for idle work alone.
    this.idleTimer.unref?.();
  }

  private stopIdle(): void {
    if (this.idleTimer) {
      clearInterval(this.idleTimer);
      this.idleTimer = null;
    }
  }

  private async handleCall(subject: string, reply: string, data: Uint8Array): Promise<void> {
    if (!this.nc) return;
    const env = decode(sc.decode(data));
    let resp: Envelope;
    if (env.kind !== "call") {
      resp = { v: 1, id: env.id, kind: "error",
               error: { code: "bad-envelope", message: "expected call envelope" } };
    } else {
      const t = this.tools.find((t) => t.name === env.tool);
      if (!t) {
        resp = { v: 1, id: env.id, kind: "error",
                 error: { code: "no-tool",
                          message: `component ${this.name} has no tool '${env.tool}'` } };
      } else {
        try {
          const res = await t.handler(this, env.args);
          resp = { v: 1, id: env.id, kind: "result", args: res };
        } catch (err) {
          resp = { v: 1, id: env.id, kind: "error",
                   error: { code: "boom", message: String(err) } };
        }
      }
    }
    if (reply) {
      this.nc.publish(reply, sc.encode(encode(resp)));
    }
  }
}

const logLevels = ["debug", "info", "warn", "error"] as const;

function shouldLog(level: string, threshold: string): boolean {
  const levelIndex = logLevels.indexOf(level as (typeof logLevels)[number]);
  if (levelIndex < 0) {
    throw new Error(`invalid log level '${level}' (debug|info|warn|error)`);
  }
  let thresholdIndex = logLevels.indexOf(
    threshold as (typeof logLevels)[number]
  );
  if (thresholdIndex < 0) thresholdIndex = logLevels.indexOf("info");
  return levelIndex >= thresholdIndex;
}

/** Create a component with the given bus identity. */
export function newComponent(name: string, version: string): Component {
  return new Component(name, version);
}

export default { newComponent, Component };
