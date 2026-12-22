// C0 spike: per-user Remote bridge container controlled by a Worker + DO.
// Spike code only; not a product path. See ../README.md.
import { Container, getContainer } from "@cloudflare/containers";

export interface Env {
  REMOTE_BRIDGE: DurableObjectNamespace<RemoteBridge>;
  SPIKE_KEY: string; // hub-only secret for control routes
  STATE_KEY: string; // base64 32-byte AES key wrapping stored bridge state
  SLEEP_AFTER?: string;
}

type Ev = { t: number; kind: string; detail?: unknown };

export class RemoteBridge extends Container<Env> {
  sleepAfter = "1m";
  enableInternet = true;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    if (env.SLEEP_AFTER) this.sleepAfter = env.SLEEP_AFTER;
  }

  private async log(kind: string, detail?: unknown) {
    const evs = ((await this.ctx.storage.get<Ev[]>("events")) ?? []).slice(-400);
    evs.push({ t: Date.now(), kind, detail });
    await this.ctx.storage.put("events", evs);
  }

  override async onStart() { await this.log("onStart"); }
  override async onStop(p: { exitCode?: number; reason?: string }) { await this.log("onStop", p); }
  override onError(e: unknown) { void this.log("onError", String(e)); return e; }

  // The hub decides idleness. While pinned, activity expiry only renews.
  override async onActivityExpired() {
    const pinned = (await this.ctx.storage.get<boolean>("pinned")) ?? false;
    await this.log("activityExpired", { pinned });
    if (pinned) { this.renewActivityTimeout(); return; }
    await this.stop();
  }

  async control(op: string, body: any): Promise<unknown> {
    switch (op) {
      case "start": {
        const token = crypto.randomUUID();
        await this.ctx.storage.put("token", token);
        await this.ctx.storage.put("startReq", Date.now());
        await this.log("startRequested");
        await this.start({ envVars: { ...(body?.env ?? {}), SPIKE_TOKEN: token, SPIKE_ID: body?.id ?? "" } });
        await this.log("startIssued");
        return { ok: true };
      }
      case "stop": await this.log("stopRequested"); await this.stop(); return { ok: true };
      case "destroy": await this.log("destroyRequested"); await this.destroy(); return { ok: true };
      case "pin": await this.ctx.storage.put("pinned", !!body?.on); await this.log("pin", !!body?.on); return { ok: true };
      case "status": return { state: await this.getState(), pinned: await this.ctx.storage.get("pinned") ?? false, events: (await this.ctx.storage.get<Ev[]>("events")) ?? [] };
      case "clear": await this.ctx.storage.delete("events"); return { ok: true };
      case "wipe": await this.ctx.storage.deleteAll(); return { ok: true };
      default: return { error: "unknown op" };
    }
  }

  async tokenOk(tok: string | null) { return !!tok && tok === (await this.ctx.storage.get<string>("token")); }
  async beat(detail: unknown) { await this.log("beat", detail); }
  async putState(blob: ArrayBuffer) { await this.ctx.storage.put("state", blob); await this.log("statePut", { bytes: blob.byteLength }); }
  async getStateBlob() { return (await this.ctx.storage.get<ArrayBuffer>("state")) ?? null; }
  async putProviderToken(blob: ArrayBuffer) { await this.ctx.storage.put("ptok", blob); await this.log("providerTokenPut", { bytes: blob.byteLength }); }
  async getProviderToken() { return (await this.ctx.storage.get<ArrayBuffer>("ptok")) ?? null; }
}

async function aesKey(env: Env) {
  const raw = Uint8Array.from(atob(env.STATE_KEY), c => c.charCodeAt(0));
  return crypto.subtle.importKey("raw", raw, "AES-GCM", false, ["encrypt", "decrypt"]);
}

export default {
  async fetch(req: Request, env: Env): Promise<Response> {
    const url = new URL(req.url);
    const parts = url.pathname.split("/").filter(Boolean); // [kind, id, op]
    if (parts.length < 2) return new Response("not found", { status: 404 });
    const [kind, id, op] = parts;
    const stub = getContainer(env.REMOTE_BRIDGE, id);

    if (kind === "b") { // hub-only control
      if (req.headers.get("x-spike-key") !== env.SPIKE_KEY) return new Response("forbidden", { status: 403 });
      if (op === "ptok" && req.method === "PUT") { // Option A provider token, stored AES-GCM wrapped
        const key = await aesKey(env);
        const iv = crypto.getRandomValues(new Uint8Array(12));
        const ct = await crypto.subtle.encrypt({ name: "AES-GCM", iv, additionalData: new TextEncoder().encode("ptok:" + id) }, key, await req.arrayBuffer());
        const out = new Uint8Array(12 + ct.byteLength); out.set(iv); out.set(new Uint8Array(ct), 12);
        await stub.putProviderToken(out.buffer);
        return Response.json({ ok: true });
      }
      const body = req.method === "POST" ? await req.json().catch(() => ({})) : {};
      return Response.json(await stub.control(op ?? "status", { ...(body as object), id }));
    }

    // Container-originated routes authenticated with the per-start token.
    const tok = req.headers.get("x-spike-token");
    if (!(await stub.tokenOk(tok))) return new Response("forbidden", { status: 403 });
    if (kind === "ptok") {
      const blob = await stub.getProviderToken();
      if (!blob) return new Response("none", { status: 404 });
      const b = new Uint8Array(blob);
      const pt = await crypto.subtle.decrypt({ name: "AES-GCM", iv: b.slice(0, 12), additionalData: new TextEncoder().encode("ptok:" + id) }, await aesKey(env), b.slice(12));
      return new Response(pt);
    }
    if (kind === "beat") { await stub.beat(await req.json().catch(() => ({}))); return new Response("ok"); }
    if (kind === "state") {
      const key = await aesKey(env);
      if (req.method === "PUT") {
        const iv = crypto.getRandomValues(new Uint8Array(12));
        const ct = await crypto.subtle.encrypt({ name: "AES-GCM", iv, additionalData: new TextEncoder().encode(id) }, key, await req.arrayBuffer());
        const out = new Uint8Array(12 + ct.byteLength); out.set(iv); out.set(new Uint8Array(ct), 12);
        await stub.putState(out.buffer);
        return new Response("ok");
      }
      const blob = await stub.getStateBlob();
      if (!blob) return new Response("none", { status: 404 });
      const b = new Uint8Array(blob);
      const pt = await crypto.subtle.decrypt({ name: "AES-GCM", iv: b.slice(0, 12), additionalData: new TextEncoder().encode(id) }, key, b.slice(12));
      return new Response(pt);
    }
    return new Response("not found", { status: 404 });
  },
};
