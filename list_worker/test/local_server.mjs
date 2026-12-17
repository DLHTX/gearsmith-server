// The list Worker on this machine, for trying a real server and game
// against it without Cloudflare: node test/local_server.mjs [--port=8788]
// [--pass-key=<pkcs8.pem> --mock-steam]. D1 is in memory, the probe is a
// real TCP connection (node:net), private addresses are allowed, and the
// source address is the socket's. --mock-steam answers every ticket as
// account 76561198000000001 owning the game (never use real keys here).
import { createServer } from "node:http";
import { connect } from "node:net";
import { readFileSync } from "node:fs";
import { handle } from "../src/app.js";
import { PROBE_TAG, PROBE_WAIT_MS } from "../src/probe.js";
import { fakeD1 } from "./support.mjs";

const args = Object.fromEntries(process.argv.slice(2).map((a) => a.replace(/^--/, "").split("=")));
const port = Number(args.port || 8788);
const env = { DB: fakeD1(), ALLOW_PRIVATE: "1" };
if (args["pass-key"]) {
  env.PASS_PRIVATE_KEY = readFileSync(args["pass-key"], "utf8");
  env.STEAM_WEB_API_KEY = "mock";
}

function probe(address, at, nonce) {
  return new Promise((resolve, reject) => {
    const socket = connect({ host: address, port: at });
    let text = "";
    const timer = setTimeout(() => {
      socket.destroy();
      reject(new Error("timeout"));
    }, PROBE_WAIT_MS);
    socket.on("connect", () => socket.write(`${PROBE_TAG} ${nonce}\n`));
    socket.on("data", (data) => {
      text += data.toString("utf8");
      const end = text.indexOf("\n");
      if (end >= 0) {
        clearTimeout(timer);
        socket.destroy();
        resolve(text.slice(0, end));
      }
    });
    socket.on("error", (error) => {
      clearTimeout(timer);
      reject(error);
    });
  });
}

const mockSteam = async (url) => {
  const u = new URL(url);
  if (u.pathname.includes("AuthenticateUserTicket")) {
    return new Response(JSON.stringify({ response: { params: { result: "OK", steamid: "76561198000000001", ownersteamid: "76561198000000001" } } }));
  }
  return new Response(JSON.stringify({ appownership: { ownsapp: true } }));
};

createServer(async (req, res) => {
  const chunks = [];
  for await (const chunk of req) chunks.push(chunk);
  const headers = new Headers();
  for (const [k, v] of Object.entries(req.headers)) if (typeof v === "string") headers.set(k, v);
  headers.set("cf-connecting-ip", req.socket.remoteAddress.replace(/^::ffff:/, ""));
  const body = chunks.length && req.method !== "GET" ? Buffer.concat(chunks) : undefined;
  const request = new Request(`http://127.0.0.1:${port}${req.url}`, { method: req.method, headers, body });
  const response = await handle(request, env, {
    now: () => Date.now(),
    probe,
    fetch: args["mock-steam"] !== undefined ? mockSteam : () => Promise.reject(new Error("no Steam here")),
    cache: null,
  });
  res.writeHead(response.status, Object.fromEntries(response.headers));
  res.end(Buffer.from(await response.arrayBuffer()));
  console.log(`${req.method} ${req.url} -> ${response.status}`);
}).listen(port, "127.0.0.1", () => console.log(`list worker on http://127.0.0.1:${port}`));
