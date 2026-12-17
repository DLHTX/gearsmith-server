// The public server list and the Steam pass (README.md
// 决定三, 决定二, 决定五). Everything Cloudflare-only comes in through `deps`
// (index.js passes the real ones, the tests fakes), so this file runs in
// Node as it is.
//
//   GET  /v1/servers        the list (cached 30 s at the edge)
//   GET  /v1/cert/<id>      one listed server's certificate (PEM), for pinning
//   POST /v1/announce       a server registers or heartbeats (signed)
//   POST /v1/pass           a Steam Web API ticket -> a signed pass
//
// Announce: {"payload": "<json>", "key": "<spki base64>", "sig": "<base64>"}.
// The signature is over the payload's UTF-8 bytes with the server's own RSA
// key (its id is the sha256 of that key). The payload carries its own time
// in ms ("ts"): it must be within CLOCK_MS of ours and later than the last
// one taken from that key, so a captured announcement cannot be replayed.
// The address listed is the one the request came from, never one in the
// payload; the TCP probe (probe.js) checks the server answers there.

import { cleanText, cleanColor, NAME_MOST, MOTD_MOST } from "./text.js";
import { importServerKey, verify, sha256Hex, certFingerprint, importPrivatePem, sign, bytesToB64 } from "./crypto.js";
import { probeText, PROBE_TAG } from "./probe.js";
import { checkTicket, APPS } from "./steam.js";

export const HEARTBEAT_S = 60;
// Three missed heartbeats and a bit: off the list.
export const STALE_S = 200;
// Rows nobody refreshed for a day are deleted (cron).
export const FORGET_S = 86400;
export const CLOCK_MS = 120000;
export const PROBE_EVERY_S = 1800;
export const PROBE_RETRY_S = 60;
// Servers listed from one address at once, and in all.
export const PER_ADDRESS = 4;
export const MAX_SERVERS = 500;
export const BODY_MOST = 12288;
export const PAYLOAD_MOST = 8192;
export const LIST_CACHE_S = 30;
export const PASS_SECONDS = 3600;
export const TICKET_MOST = 4096;

const JSON_HEADERS = { "content-type": "application/json; charset=utf-8" };

function reply(status, body, extra = {}) {
  return new Response(JSON.stringify(body), { status, headers: { ...JSON_HEADERS, ...extra } });
}

function fail(status, error, detail) {
  return reply(status, detail ? { ok: false, error, detail } : { ok: false, error });
}

export async function handle(request, env, deps) {
  const url = new URL(request.url);
  try {
    if (request.method === "GET" && url.pathname === "/v1/servers") return await listServers(request, env, deps);
    if (request.method === "GET" && url.pathname.startsWith("/v1/cert/")) return await serverCert(url.pathname.slice(9), env);
    if (request.method === "POST" && url.pathname === "/v1/announce") return await announce(request, env, deps);
    if (request.method === "POST" && url.pathname === "/v1/pass") return await issuePass(request, env, deps);
    if (request.method === "GET" && url.pathname === "/") return new Response("GEARSMITH server list\n", { headers: { "content-type": "text/plain" } });
    return fail(404, "not_found");
  } catch (error) {
    // Never the request or a key in the log: only what broke.
    console.error("list worker:", error && error.message);
    return fail(500, "internal");
  }
}

// ------------------------------------------------------------ helpers

export function sourceAddress(request) {
  return (request.headers.get("cf-connecting-ip") || "").trim();
}

// A LAN, loopback or otherwise non-public address: never listed.
export function privateAddress(address) {
  const text = address.toLowerCase();
  const mapped = text.match(/^::ffff:(\d+\.\d+\.\d+\.\d+)$/);
  const v4 = mapped ? mapped[1] : text;
  const parts = v4.split(".");
  if (parts.length === 4 && parts.every((p) => /^\d{1,3}$/.test(p) && Number(p) <= 255)) {
    const [a, b] = parts.map(Number);
    return a === 0 || a === 10 || a === 127 || a >= 224 || (a === 169 && b === 254) || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168) || (a === 100 && b >= 64 && b <= 127);
  }
  if (!text.includes(":")) return true; // not an address at all
  return text === "::" || text === "::1" || /^f[cd]/.test(text) || /^fe[89ab]/.test(text) || /^ff/.test(text);
}

async function limited(binding, key) {
  if (!binding) return false;
  const { success } = await binding.limit({ key });
  return !success;
}

async function readJson(request, most) {
  const length = Number(request.headers.get("content-length") || 0);
  if (length > most) return null;
  const text = await request.text();
  if (text.length > most) return null;
  try {
    const value = JSON.parse(text);
    return value && typeof value === "object" && !Array.isArray(value) ? value : null;
  } catch {
    return null;
  }
}

function intIn(value, low, high) {
  return Number.isInteger(value) && value >= low && value <= high;
}

async function banned(env, address, id) {
  const row = await env.DB.prepare("SELECT 1 AS hit FROM bans WHERE (kind = 'address' AND value = ?1) OR (kind = 'id' AND value = ?2) LIMIT 1")
    .bind(address, id || "")
    .first();
  return !!row;
}

// ------------------------------------------------------------ the list

const LIST_SQL = `SELECT s.id, s.name, s.color, s.motd, s.address, s.port, s.players, s.max_players, s.lobbies, s.max_lobbies,
  s.lobby_size, s.mods, s.mods_bytes, s.enc, s.fingerprint, s.protocol, s.steam
FROM servers s
WHERE s.seen >= ?1
  AND s.id NOT IN (SELECT value FROM bans WHERE kind = 'id')
  AND s.address NOT IN (SELECT value FROM bans WHERE kind = 'address')
ORDER BY s.players DESC, s.name ASC
LIMIT ?2`;

async function listServers(request, env, deps) {
  const cache = deps.cache;
  const key = new Request(new URL("/v1/servers", request.url).toString());
  if (cache) {
    const hit = await cache.match(key);
    if (hit) return hit;
  }
  const now = Math.floor(deps.now() / 1000);
  const { results } = await env.DB.prepare(LIST_SQL).bind(now - STALE_S, MAX_SERVERS).all();
  const servers = results.map((row) => ({
    id: row.id, name: row.name, color: row.color, motd: row.motd, address: row.address, port: row.port,
    players: row.players, max_players: row.max_players, lobbies: row.lobbies, max_lobbies: row.max_lobbies,
    lobby_size: row.lobby_size, mods: row.mods, mods_bytes: row.mods_bytes, enc: !!row.enc,
    fingerprint: row.fingerprint, protocol: row.protocol, steam: !!row.steam,
  }));
  const response = reply(200, { v: 1, at: now, every: HEARTBEAT_S, servers }, { "cache-control": `public, max-age=${LIST_CACHE_S}` });
  if (cache) {
    const kept = response.clone();
    const put = cache.put(key, kept);
    if (deps.waitUntil) deps.waitUntil(put);
    else await put;
  }
  return response;
}

async function serverCert(id, env) {
  if (!/^[0-9a-f]{64}$/.test(id)) return fail(400, "id");
  const row = await env.DB.prepare("SELECT cert, fingerprint FROM servers WHERE id = ?1").bind(id).first();
  if (!row || !row.cert) return fail(404, "not_found");
  return reply(200, { id, cert: row.cert, fingerprint: row.fingerprint }, { "cache-control": "public, max-age=60" });
}

// ------------------------------------------------------------ announce

// The payload's fields, checked and cleaned (the same rules as the server's
// own config, server_config.gd, and the game's RelayProtocol). null: refused.
export async function cleanPayload(value) {
  if (!value || typeof value !== "object" || Array.isArray(value)) return null;
  if (value.v !== 1 || !intIn(value.ts, 1, Number.MAX_SAFE_INTEGER)) return null;
  if (!intIn(value.port, 1024, 65534)) return null;
  const name = cleanText(value.name, NAME_MOST);
  if (!name) return null;
  const counts = [
    ["players", 0, 4000], ["max_players", 2, 4000], ["lobbies", 0, 4000], ["max_lobbies", 1, 4000],
    ["lobby_size", 2, 4], ["mods", 0, 32], ["mods_bytes", 0, 128 << 20], ["protocol", 1, 1000],
  ];
  const out = { ts: value.ts, port: value.port, name, color: cleanColor(value.color), motd: cleanText(value.motd, MOTD_MOST) };
  for (const [field, low, high] of counts) {
    if (!intIn(value[field], low, high)) return null;
    out[field] = value[field];
  }
  if (typeof value.enc !== "boolean" || typeof value.steam !== "boolean") return null;
  out.enc = value.enc;
  out.steam = value.steam;
  out.cert = "";
  out.fingerprint = "";
  if (out.enc) {
    const print = await certFingerprint(value.cert);
    if (!print) return null;
    out.cert = value.cert;
    out.fingerprint = print;
  }
  return out;
}

async function announce(request, env, deps) {
  const address = sourceAddress(request);
  if (!address) return fail(400, "address");
  if (privateAddress(address) && env.ALLOW_PRIVATE !== "1") return fail(403, "address", "only servers on a public address are listed");
  if (await limited(env.GLOBAL_RATE, "announce")) return fail(429, "rate");
  if (await limited(env.ANNOUNCE_RATE, address)) return fail(429, "rate");
  const body = await readJson(request, BODY_MOST);
  if (!body || typeof body.payload !== "string" || body.payload.length > PAYLOAD_MOST || typeof body.key !== "string" || typeof body.sig !== "string") return fail(400, "body");
  const imported = await importServerKey(body.key);
  if (!imported) return fail(400, "key");
  if (!(await verify(imported.key, body.payload, body.sig))) return fail(401, "signature");
  const id = await sha256Hex(imported.der);
  if (await banned(env, address, id)) {
    await env.DB.prepare("DELETE FROM servers WHERE id = ?1").bind(id).run();
    return fail(403, "banned");
  }
  let parsed;
  try {
    parsed = JSON.parse(body.payload);
  } catch {
    return fail(400, "payload");
  }
  const nowMs = deps.now();
  const now = Math.floor(nowMs / 1000);
  if (parsed && parsed.bye === true && intIn(parsed.ts, 1, Number.MAX_SAFE_INTEGER)) {
    // A server going away: off the list now (signed and fresh like the rest).
    if (Math.abs(parsed.ts - nowMs) > CLOCK_MS) return fail(400, "clock");
    const row = await env.DB.prepare("SELECT ts FROM servers WHERE id = ?1").bind(id).first();
    if (row && parsed.ts <= row.ts) return fail(409, "replay");
    await env.DB.prepare("DELETE FROM servers WHERE id = ?1").bind(id).run();
    return reply(200, { ok: true, listed: false });
  }
  const info = await cleanPayload(parsed);
  if (!info) return fail(400, "payload");
  if (Math.abs(info.ts - nowMs) > CLOCK_MS) return fail(400, "clock", "the server's clock is off by more than two minutes");
  const row = await env.DB.prepare("SELECT ts, address, port, probed, seen FROM servers WHERE id = ?1").bind(id).first();
  if (row && info.ts <= row.ts) return fail(409, "replay");
  const moved = !row || row.address !== address || row.port !== info.port;
  if (moved || row.seen < now - STALE_S) {
    // A new entry (or one coming back): room for it?
    const here = await env.DB.prepare("SELECT COUNT(*) AS n FROM servers WHERE address = ?1 AND seen >= ?2 AND id != ?3").bind(address, now - STALE_S, id).first();
    if (here.n >= PER_ADDRESS) return fail(429, "per_address");
    const all = await env.DB.prepare("SELECT COUNT(*) AS n FROM servers WHERE seen >= ?1 AND id != ?2").bind(now - STALE_S, id).first();
    if (all.n >= MAX_SERVERS) return fail(503, "full");
  }
  let probed = row && !moved ? row.probed : 0;
  if (moved || probed < now - PROBE_EVERY_S) {
    const target = address.includes(":") ? `[${address}]:${info.port}` : `${address}:${info.port}`;
    const last = await env.DB.prepare("SELECT at, ok FROM probes WHERE target = ?1").bind(target).first();
    if (last && last.at > now - PROBE_RETRY_S && !last.ok) return fail(425, "probe_wait", "try again in a minute");
    const nonce = bytesToB64(crypto.getRandomValues(new Uint8Array(18))).replace(/[+/=]/g, "x");
    let ok = false;
    try {
      const line = String(await deps.probe(address, info.port, nonce));
      const [tag, sig] = line.trim().split(" ");
      ok = tag === PROBE_TAG && (await verify(imported.key, probeText(nonce, id), sig || ""));
    } catch {
      ok = false;
    }
    await env.DB.prepare("INSERT INTO probes (target, at, ok) VALUES (?1, ?2, ?3) ON CONFLICT(target) DO UPDATE SET at = ?2, ok = ?3").bind(target, now, ok ? 1 : 0).run();
    if (!ok) {
      await env.DB.prepare("DELETE FROM servers WHERE id = ?1").bind(id).run();
      return fail(412, "unreachable", `nothing answered on TCP ${info.port} at ${address}: open UDP and TCP port ${info.port} to this computer`);
    }
    probed = now;
  }
  await env.DB.prepare(
    `INSERT INTO servers (id, pubkey, address, port, ts, seen, probed, name, color, motd, players, max_players, lobbies, max_lobbies,
       lobby_size, mods, mods_bytes, enc, cert, fingerprint, protocol, steam)
     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21, ?22)
     ON CONFLICT(id) DO UPDATE SET pubkey = ?2, address = ?3, port = ?4, ts = ?5, seen = ?6, probed = ?7, name = ?8, color = ?9,
       motd = ?10, players = ?11, max_players = ?12, lobbies = ?13, max_lobbies = ?14, lobby_size = ?15, mods = ?16,
       mods_bytes = ?17, enc = ?18, cert = ?19, fingerprint = ?20, protocol = ?21, steam = ?22`,
  )
    .bind(id, body.key, address, info.port, info.ts, now, probed, info.name, info.color, info.motd, info.players, info.max_players,
      info.lobbies, info.max_lobbies, info.lobby_size, info.mods, info.mods_bytes, info.enc ? 1 : 0, info.cert, info.fingerprint,
      info.protocol, info.steam ? 1 : 0)
    .run();
  return reply(200, { ok: true, listed: true, id, address, every: HEARTBEAT_S });
}

// ------------------------------------------------------------ the pass

// {"ticket": hex, "server": id, "app": 5467120 | 5470870} -> {"pass"}.
// The pass: base64(payload json) + "." + base64(signature over those
// payload bytes), payload {"v": 1, "sid": "7656...", "app", "ed", "srv",
// "iat", "exp"} (seconds). The relay checks it offline with the public key
// beside it (pass_public.pem) and that "srv" is its own id.
async function issuePass(request, env, deps) {
  const address = sourceAddress(request);
  if (await limited(env.PASS_GLOBAL_RATE, "pass")) return fail(429, "rate");
  if (await limited(env.PASS_RATE, address || "none")) return fail(429, "rate");
  if (!env.STEAM_WEB_API_KEY || !env.PASS_PRIVATE_KEY) return fail(503, "not_set_up");
  const body = await readJson(request, TICKET_MOST + 512);
  if (!body || typeof body.ticket !== "string" || !/^[0-9a-fA-F]{16,4096}$/.test(body.ticket) || body.ticket.length % 2 !== 0) return fail(400, "ticket");
  if (typeof body.server !== "string" || !/^[0-9a-f]{64}$/.test(body.server)) return fail(400, "server");
  if (!APPS[body.app]) return fail(400, "app");
  const checked = await checkTicket({
    fetchFn: deps.fetch, key: env.STEAM_WEB_API_KEY, base: env.STEAM_API_BASE || undefined,
    ticket: body.ticket.toUpperCase(), app: body.app, serverId: body.server,
  });
  if (checked.error) return fail(checked.error === "steam" ? 502 : 403, checked.error);
  const now = Math.floor(deps.now() / 1000);
  const payload = JSON.stringify({ v: 1, sid: checked.steamid, app: checked.app, ed: checked.edition, srv: body.server, iat: now, exp: now + PASS_SECONDS });
  const key = await importPrivatePem(env.PASS_PRIVATE_KEY);
  const pass = `${bytesToB64(new TextEncoder().encode(payload))}.${await sign(key, payload)}`;
  return reply(200, { ok: true, pass, exp: now + PASS_SECONDS });
}

// ------------------------------------------------------------ cron

export async function sweep(env, nowMs) {
  const now = Math.floor(nowMs / 1000);
  await env.DB.prepare("DELETE FROM servers WHERE seen < ?1").bind(now - FORGET_S).run();
  await env.DB.prepare("DELETE FROM probes WHERE at < ?1").bind(now - 3600).run();
}
