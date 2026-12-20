// @trace order:3006-bqxi, spec:inference-policy-router
//
// Passes bytes between the routers of one fleet. The routers encrypt end to end
// (Noise XX, plan/fleet/peers), so nothing here can read a payload, and nothing
// here is stored or logged.
//
// Wire, per WebSocket:
//   relay -> host  {"t":"challenge","epk":hex,"nonce":hex}
//   host -> relay  {"t":"prove","host":name,"mac":hex}
//   relay -> host  {"t":"peers","hosts":[name]}   now, and at every change
//   both           binary: [n][n bytes: host name][payload]. Outbound the name is
//                  the receiver; the relay replaces it by the sender's.
//   relay -> host  {"t":"gone","host":name}       that frame had no receiver
//   host -> relay  "ping", answered "pong" without waking the object
//
// mac = HMAC-SHA256(X25519(host key, epk), "tillandsias-fleet-relay/1\n" + name
// + "\n" + nonce). The proof uses the key the host already has, so the relay
// holds public keys only and no secret has to be set or rotated.

import { DurableObject } from "cloudflare:workers";
import landed from "./peers.json";

export const FRAME_MAX = 128 * 1024;
/// Sockets that have not proved a host yet, and how long each may take.
export const PENDING_MAX = 16;
export const PROVE_WITHIN_MS = 10_000;
const CONTEXT = "tillandsias-fleet-relay/1";
const NAME_RE = /^[a-z0-9][a-z0-9-]{0,62}$/;

type State = { pending: { key: JsonWebKey; nonce: string; since: number } } | { host: string };

const hex = (b: ArrayBuffer | Uint8Array) =>
  [...new Uint8Array(b)].map((x) => x.toString(16).padStart(2, "0")).join("");

function unhex(s: unknown, bytes: number): Uint8Array<ArrayBuffer> | null {
  if (typeof s !== "string" || s.length !== bytes * 2 || !/^[0-9a-f]*$/.test(s)) return null;
  const out = new Uint8Array(bytes);
  for (let i = 0; i < bytes; i++) out[i] = parseInt(s.slice(2 * i, 2 * i + 2), 16);
  return out;
}

export class Relay extends DurableObject {
  /// Host name to X25519 public key (hex). Tests replace it.
  peers: Record<string, string> = landed;

  constructor(ctx: DurableObjectState, env: unknown) {
    super(ctx, env as never);
    ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
  }

  allowed(): number {
    return Object.keys(this.peers).length;
  }

  async fetch(): Promise<Response> {
    if (this.sockets().filter(([, s]) => "pending" in s).length >= PENDING_MAX) {
      return new Response("busy", { status: 503 });
    }
    const pair = (await crypto.subtle.generateKey({ name: "X25519" }, true, ["deriveBits"])) as CryptoKeyPair;
    const nonce = hex(crypto.getRandomValues(new Uint8Array(32)));
    const { 0: client, 1: server } = new WebSocketPair();
    this.ctx.acceptWebSocket(server);
    const key = (await crypto.subtle.exportKey("jwk", pair.privateKey)) as JsonWebKey;
    server.serializeAttachment({ pending: { key, nonce, since: Date.now() } } satisfies State);
    const epk = hex((await crypto.subtle.exportKey("raw", pair.publicKey)) as ArrayBuffer);
    server.send(JSON.stringify({ t: "challenge", epk, nonce }));
    if ((await this.ctx.storage.getAlarm()) === null) await this.ctx.storage.setAlarm(Date.now() + PROVE_WITHIN_MS);
    return new Response(null, { status: 101, webSocket: client });
  }

  /// Runs only while a socket is unproved.
  async alarm(): Promise<void> {
    let left = false;
    for (const [ws, s] of this.sockets()) {
      if (!("pending" in s)) continue;
      if (Date.now() - s.pending.since >= PROVE_WITHIN_MS) ws.close(4401, "not proved in time");
      else left = true;
    }
    if (left) await this.ctx.storage.setAlarm(Date.now() + PROVE_WITHIN_MS);
  }

  async webSocketMessage(ws: WebSocket, msg: string | ArrayBuffer): Promise<void> {
    const state = ws.deserializeAttachment() as State;
    if ("pending" in state) {
      const host = typeof msg === "string" ? await this.proved(msg, state.pending) : null;
      if (!host) return ws.close(4401, "not admitted");
      // A host has one link: a router that restarted takes over from its old one.
      for (const [other, s] of this.sockets()) if ("host" in s && s.host === host) this.drop(other, 4409, "replaced");
      ws.serializeAttachment({ host } satisfies State);
      return this.announce();
    }
    if (typeof msg === "string") return this.drop(ws, 4400, "unexpected text");
    const frame = new Uint8Array(msg);
    const n = frame[0] ?? 0;
    if (frame.length > FRAME_MAX || n === 0 || frame.length < 1 + n) return this.drop(ws, 4400, "bad frame");
    const to = new TextDecoder().decode(frame.subarray(1, 1 + n));
    const peer = this.sockets().find(([, s]) => "host" in s && s.host === to);
    if (!peer || to === state.host) {
      return ws.send(JSON.stringify({ t: "gone", host: NAME_RE.test(to) ? to : "" }));
    }
    const from = new TextEncoder().encode(state.host);
    const out = new Uint8Array(1 + from.length + frame.length - 1 - n);
    out[0] = from.length;
    out.set(from, 1);
    out.set(frame.subarray(1 + n), 1 + from.length);
    peer[0].send(out);
  }

  webSocketClose(ws: WebSocket): void {
    this.left(ws);
  }

  webSocketError(ws: WebSocket): void {
    this.left(ws);
  }

  private async proved(msg: string, p: { key: JsonWebKey; nonce: string }): Promise<string | null> {
    let m: { t?: unknown; host?: unknown; mac?: unknown } | null;
    try {
      m = JSON.parse(msg.slice(0, 1024));
    } catch {
      return null;
    }
    const mac = unhex(m?.mac, 32);
    if (m?.t !== "prove" || typeof m.host !== "string" || !NAME_RE.test(m.host) || !mac) return null;
    const pub = Object.hasOwn(this.peers, m.host) ? unhex(this.peers[m.host], 32) : null;
    if (!pub) return null;
    try {
      const mine = await crypto.subtle.importKey("jwk", p.key, { name: "X25519" }, false, ["deriveBits"]);
      const theirs = await crypto.subtle.importKey("raw", pub, { name: "X25519" }, false, []);
      const shared = await crypto.subtle.deriveBits({ name: "X25519", public: theirs } as never, mine, 256);
      const key = await crypto.subtle.importKey("raw", shared, { name: "HMAC", hash: "SHA-256" }, false, ["verify"]);
      const text = new TextEncoder().encode(`${CONTEXT}\n${m.host}\n${p.nonce}`);
      return (await crypto.subtle.verify("HMAC", key, mac, text)) ? m.host : null;
    } catch {
      return null;
    }
  }

  private sockets(): [WebSocket, State][] {
    return this.ctx
      .getWebSockets()
      .filter((ws) => ws.readyState === WebSocket.OPEN)
      .map((ws) => [ws, ws.deserializeAttachment() as State]);
  }

  private announce(): void {
    const hosts = this.sockets().flatMap(([ws, s]) => ("host" in s ? [{ ws, host: s.host }] : []));
    for (const { ws, host } of hosts) {
      ws.send(JSON.stringify({ t: "peers", hosts: hosts.map((h) => h.host).filter((h) => h !== host).sort() }));
    }
  }

  private drop(ws: WebSocket, code: number, why: string): void {
    ws.close(code, why);
    this.announce();
  }

  private left(ws: WebSocket): void {
    if ("host" in (ws.deserializeAttachment() as State)) this.announce();
  }
}
