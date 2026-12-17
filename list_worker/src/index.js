// Cloudflare entry: the real clock, probe, fetch and edge cache (app.js
// takes them as `deps`, so the tests run the same code in Node).
import { handle, sweep } from "./app.js";
import { tcpProbe } from "./probe.js";

export default {
  async fetch(request, env, ctx) {
    return handle(request, env, {
      now: () => Date.now(),
      probe: tcpProbe,
      fetch: (url) => fetch(url),
      cache: caches.default,
      waitUntil: (promise) => ctx.waitUntil(promise),
    });
  },
  async scheduled(_event, env, ctx) {
    ctx.waitUntil(sweep(env, Date.now()));
  },
};
