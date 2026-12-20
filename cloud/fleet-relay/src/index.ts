// @trace order:3006-bqxi, spec:inference-policy-router
//
// The Worker in front of the one relay object. It checks the shape of a request
// and nothing else; who may link is decided in relay.ts.

import type { Relay } from "./relay";

export { Relay } from "./relay";

export interface Env {
  RELAY: DurableObjectNamespace<Relay>;
}

export default {
  async fetch(req: Request, env: Env): Promise<Response> {
    const path = new URL(req.url).pathname;
    const relay = env.RELAY.getByName("fleet");
    if (req.method === "GET" && path === "/healthz") {
      // Asks the object, so an answer also proves its binding.
      return Response.json({ service: "tillandsias-fleet-relay", up: true, hosts_allowed: await relay.allowed() });
    }
    if (req.method !== "GET" || path !== "/v1/link") return new Response("not found", { status: 404 });
    if (req.headers.get("upgrade")?.toLowerCase() !== "websocket") {
      return new Response("websocket only", { status: 426 });
    }
    return relay.fetch(req);
  },
};
