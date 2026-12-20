// @trace order:3006-bqxi, spec:inference-policy-router
import { env, runInDurableObject } from "cloudflare:test";
import { beforeAll, beforeEach, expect, it } from "vitest";
import worker, { type Env } from "../src/index";
import { FRAME_MAX, PENDING_MAX, PROVE_WITHIN_MS, type Relay } from "../src/relay";

const E = env as unknown as Env;
const stub = () => E.RELAY.getByName("fleet");
const hex = (b: ArrayBuffer | Uint8Array) => [...new Uint8Array(b)].map((x) => x.toString(16).padStart(2, "0")).join("");
const bytes = (s: string) => Uint8Array.from(s.match(/../g) ?? [], (x) => parseInt(x, 16));
const gen = async () => (await crypto.subtle.generateKey({ name: "X25519" }, true, ["deriveBits"])) as CryptoKeyPair;
const keys: Record<string, CryptoKeyPair> = {};

class Link {
  texts: any[] = [];
  frames: { from: string; payload: string }[] = [];
  closed: { code: number; reason: string } | null = null;
  constructor(readonly ws: WebSocket) {
    ws.binaryType = "arraybuffer";
    ws.addEventListener("message", (e) => {
      if (typeof e.data === "string") return void this.texts.push(e.data === "pong" ? e.data : JSON.parse(e.data));
      const f = new Uint8Array(e.data as ArrayBuffer);
      const d = new TextDecoder();
      this.frames.push({ from: d.decode(f.subarray(1, 1 + f[0])), payload: d.decode(f.subarray(1 + f[0])) });
    });
    ws.addEventListener("close", (e) => {
      this.closed = { code: e.code, reason: e.reason };
    });
    ws.accept();
  }
  async until<T>(what: string, f: () => T | undefined | null | false): Promise<T> {
    for (let i = 0; i < 200; i++) {
      const v = f();
      if (v) return v;
      await new Promise((r) => setTimeout(r, 10));
    }
    throw new Error(`never: ${what}; texts ${JSON.stringify(this.texts)} closed ${JSON.stringify(this.closed)}`);
  }
  peers = (...hosts: string[]) =>
    this.until(`peers ${hosts}`, () => {
      const last = this.texts.filter((t) => t.t === "peers").at(-1);
      return last && JSON.stringify(last.hosts) === JSON.stringify(hosts);
    });
  send(to: string, payload: string) {
    const n = new TextEncoder().encode(to);
    this.ws.send(Uint8Array.from([n.length, ...n, ...new TextEncoder().encode(payload)]));
  }
}

const get = (path: string, headers: Record<string, string> = {}) =>
  worker.fetch(new Request(`https://relay.test${path}`, { headers }), E);

async function open(): Promise<Link> {
  const r = await get("/v1/link", { upgrade: "websocket" });
  expect(r.status).toBe(101);
  return new Link(r.webSocket!);
}

async function prove(l: Link, host: string, key: CryptoKeyPair, nonce?: string) {
  const c = await l.until("challenge", () => l.texts.find((t) => t.t === "challenge"));
  const epk = await crypto.subtle.importKey("raw", bytes(c.epk), { name: "X25519" }, false, []);
  const shared = await crypto.subtle.deriveBits({ name: "X25519", public: epk } as never, key.privateKey, 256);
  const mac = await crypto.subtle.importKey("raw", shared, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const text = new TextEncoder().encode(`tillandsias-fleet-relay/1\n${host}\n${nonce ?? c.nonce}`);
  l.ws.send(JSON.stringify({ t: "prove", host, mac: hex(await crypto.subtle.sign("HMAC", mac, text)) }));
}

async function join(host: string): Promise<Link> {
  const l = await open();
  await prove(l, host, keys[host]);
  await l.until("admitted", () => l.texts.some((t) => t.t === "peers"));
  return l;
}

beforeAll(async () => {
  for (const h of ["alpha", "beta", "gamma"]) keys[h] = await gen();
});
beforeEach(async () => {
  const pub: Record<string, string> = {};
  for (const h of ["alpha", "beta"]) pub[h] = hex((await crypto.subtle.exportKey("raw", keys[h].publicKey)) as ArrayBuffer);
  await runInDurableObject(stub(), (o: Relay, ctx) => {
    for (const ws of ctx.getWebSockets()) ws.close(1000, "next test");
    o.peers = pub;
  });
});

it("says it is up, and nothing else without a WebSocket", async () => {
  expect(await (await get("/healthz")).json()).toEqual({ service: "tillandsias-fleet-relay", up: true, hosts_allowed: 2 });
  expect((await get("/v1/link")).status).toBe(426);
  expect((await get("/")).status).toBe(404);
});

it("passes bytes between two hosts and names the sender", async () => {
  const a = await join("alpha");
  await a.peers();
  const b = await join("beta");
  await a.peers("beta");
  await b.peers("alpha");
  a.send("beta", "one");
  a.send("beta", "two");
  b.send("alpha", "back");
  await b.until("two frames", () => b.frames.length === 2);
  expect(b.frames).toEqual([{ from: "alpha", payload: "one" }, { from: "alpha", payload: "two" }]);
  await a.until("reply", () => a.frames.length === 1);
  expect(a.frames).toEqual([{ from: "beta", payload: "back" }]);
});

it("refuses a host it has no key for, a wrong key, and a replayed proof", async () => {
  const arms: [string, CryptoKeyPair, string?][] = [
    ["gamma", keys.gamma],
    ["alpha", keys.gamma],
    ["alpha", keys.alpha, "00".repeat(32)],
    ["constructor", keys.gamma],
  ];
  const a = await join("beta");
  for (const [host, key, nonce] of arms) {
    const l = await open();
    await prove(l, host, key, nonce);
    expect((await l.until("close", () => l.closed)).code).toBe(4401);
    expect(l.texts.map((t) => t.t)).toEqual(["challenge"]);
  }
  await a.peers();
});

it("takes no frame before the proof", async () => {
  const b = await join("beta");
  const l = await open();
  l.send("beta", "sneak");
  expect((await l.until("close", () => l.closed)).code).toBe(4401);
  b.ws.send("ping");
  await b.until("pong", () => b.texts.includes("pong"));
  expect(b.frames).toEqual([]);
});

it("tells a host when its peer is gone, so it can end the job", async () => {
  const a = await join("alpha");
  const b = await join("beta");
  await a.peers("beta");
  b.ws.close(1000, "bye");
  await a.peers();
  a.send("beta", "late");
  await a.until("gone", () => a.texts.some((t) => t.t === "gone" && t.host === "beta"));
});

it("lets a restarted router take over from its old link", async () => {
  const old = await join("alpha");
  const b = await join("beta");
  const fresh = await join("alpha");
  expect((await old.until("close", () => old.closed)).code).toBe(4409);
  await b.peers("alpha");
  b.send("alpha", "hi");
  await fresh.until("frame", () => fresh.frames.length === 1);
  expect(old.frames).toEqual([]);
});

it("drops a host that sends an oversized or malformed frame", async () => {
  for (const bad of [new Uint8Array(FRAME_MAX + 1).fill(1), new Uint8Array([0, 1, 2]), new Uint8Array([9, 97]), "text"]) {
    const a = await join("alpha");
    a.ws.send(bad);
    expect((await a.until("close", () => a.closed)).code).toBe(4400);
  }
});

it("bounds the links that never prove a host", async () => {
  const links = await Promise.all(Array.from({ length: PENDING_MAX }, open));
  expect((await get("/v1/link", { upgrade: "websocket" })).status).toBe(503);
  await runInDurableObject(stub(), async (o: Relay, ctx) => {
    for (const ws of ctx.getWebSockets()) {
      const s = ws.deserializeAttachment();
      if (s.pending) ws.serializeAttachment({ pending: { ...s.pending, since: Date.now() - PROVE_WITHIN_MS } });
    }
    await o.alarm();
  });
  for (const l of links) expect((await l.until("close", () => l.closed)).code).toBe(4401);
  await join("alpha");
});

it("admits nobody when no key is landed", async () => {
  await runInDurableObject(stub(), (o: Relay) => void (o.peers = {}));
  const l = await open();
  await prove(l, "alpha", keys.alpha);
  expect((await l.until("close", () => l.closed)).code).toBe(4401);
});
