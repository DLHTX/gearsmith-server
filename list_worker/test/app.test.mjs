import { test } from "node:test";
import assert from "node:assert/strict";
import { generateKeyPairSync, createVerify } from "node:crypto";
import { handle, sweep, privateAddress, MAX_SERVERS, PER_ADDRESS, STALE_S, PASS_SECONDS } from "../src/app.js";
import { probeText, PROBE_TAG } from "../src/probe.js";
import { FULL_APP, DEMO_APP, ticketIdentity } from "../src/steam.js";
import { fakeD1, fakeLimiter, serverKeys, fakeCert } from "./support.mjs";

const T0 = 1_800_000_000_000;

function world({ reachable = true, limits = {} } = {}) {
  const clock = { ms: T0 };
  const servers = new Map(); // "ip|port" -> keys (who answers the probe there)
  const probes = [];
  const steamCalls = [];
  const steam = { tickets: new Map(), owners: new Set() };
  const env = {
    DB: fakeD1(),
    ANNOUNCE_RATE: fakeLimiter(limits.announce ?? 10),
    GLOBAL_RATE: fakeLimiter(limits.global ?? 100000),
    PASS_RATE: fakeLimiter(limits.pass ?? 10),
    PASS_GLOBAL_RATE: fakeLimiter(limits.passGlobal ?? 100000),
  };
  const deps = {
    now: () => clock.ms,
    probe: async (address, port, nonce) => {
      probes.push(`${address}:${port}`);
      const keys = servers.get(`${address}|${port}`);
      if (!reachable || !keys) throw new Error("refused");
      return `${PROBE_TAG} ${keys.sign(probeText(nonce, keys.id))}\n`;
    },
    fetch: async (url) => {
      steamCalls.push(url);
      const u = new URL(url);
      if (u.pathname.includes("AuthenticateUserTicket")) {
        const who = steam.tickets.get(`${u.searchParams.get("ticket")}|${u.searchParams.get("appid")}|${u.searchParams.get("identity")}`);
        const body = who ? { response: { params: { result: "OK", steamid: who, ownersteamid: who, vacbanned: false, publisherbanned: false } } } : { response: { error: { errorcode: 101, errordesc: "Invalid ticket" } } };
        return new Response(JSON.stringify(body));
      }
      if (u.pathname.includes("CheckAppOwnership")) {
        return new Response(JSON.stringify({ appownership: { ownsapp: steam.owners.has(u.searchParams.get("steamid")), permanent: true, result: "OK" } }));
      }
      return new Response("{}", { status: 404 });
    },
    cache: null,
  };
  return { clock, servers, probes, steamCalls, steam, env, deps };
}

function payload(keys, fields = {}, clock) {
  return {
    v: 1, ts: clock.ms, port: 24690, name: "\u5bbf\u820d\u8054\u673a\u670d", color: "#ffcc44", motd: "\u6b22\u8fce", players: 3, max_players: 80,
    lobbies: 1, max_lobbies: 20, lobby_size: 4, mods: 2, mods_bytes: 1500, enc: true, cert: keys.cert.pem, protocol: 4, steam: false,
    ...fields,
  };
}

async function announce(w, keys, { ip = "203.0.113.7", fields = {}, raw = null, sig = null } = {}) {
  const text = raw ?? JSON.stringify(payload(keys, fields, w.clock));
  const body = JSON.stringify({ payload: text, key: keys.key, sig: sig ?? keys.sign(text) });
  const request = new Request("https://list.test/v1/announce", { method: "POST", body, headers: { "cf-connecting-ip": ip, "content-type": "application/json" } });
  const response = await handle(request, w.env, w.deps);
  return { status: response.status, body: await response.json() };
}

function newServer(w, ip = "203.0.113.7", port = 24690) {
  const keys = serverKeys();
  keys.cert = fakeCert();
  w.servers.set(`${ip}|${port}`, keys);
  return keys;
}

async function list(w) {
  const response = await handle(new Request("https://list.test/v1/servers"), w.env, w.deps);
  assert.equal(response.status, 200);
  return (await response.json()).servers;
}

test("a signed announcement from a reachable server is listed under its source address", async () => {
  const w = world();
  const keys = newServer(w);
  const out = await announce(w, keys, { fields: { name: "  [b]\u5bbf\u820d[/b]\n\u8054\u673a\u670d ", color: "#FFCC44" } });
  assert.equal(out.status, 200, JSON.stringify(out.body));
  assert.equal(out.body.id, keys.id);
  const servers = await list(w);
  assert.equal(servers.length, 1);
  const s = servers[0];
  assert.equal(s.address, "203.0.113.7");
  assert.equal(s.port, 24690);
  assert.equal(s.name, "b\u5bbf\u820d/b\u8054\u673a\u670d");
  assert.equal(s.color, "#ffcc44");
  assert.equal(s.fingerprint, keys.cert.print);
  assert.equal(s.enc, true);
  assert.equal(s.mods, 2);
  assert.equal(s.mods_bytes, 1500);
  assert.equal(s.players, 3);
  assert.equal(s.max_players, 80);
  assert.equal(s.lobbies, 1);
  assert.equal(s.max_lobbies, 20);
  assert.equal(s.protocol, 4);
  assert.equal(s.steam, false);
  assert.deepEqual(w.probes, ["203.0.113.7:24690"]);
  // The certificate for pinning.
  const cert = await handle(new Request(`https://list.test/v1/cert/${keys.id}`), w.env, w.deps);
  assert.equal((await cert.json()).cert, keys.cert.pem);
});

test("the signature is required and must match the key", async () => {
  const w = world();
  const keys = newServer(w);
  const other = serverKeys();
  const text = JSON.stringify(payload(keys, {}, w.clock));
  assert.equal((await announce(w, keys, { raw: text, sig: other.sign(text) })).status, 401);
  assert.equal((await announce(w, keys, { raw: text, sig: "" })).status, 401);
  assert.equal((await announce(w, keys, { raw: text, sig: keys.sign(text + " ") })).status, 401);
  // Someone else's key over our text: listed under *their* id, never ours.
  const stolen = await announce(w, { ...other, cert: keys.cert }, { raw: text, sig: other.sign(text) });
  assert.notEqual(stolen.body.id, keys.id);
  assert.equal((await list(w)).filter((s) => s.id === keys.id).length, 0);
});

test("a replayed or stale announcement is refused", async () => {
  const w = world();
  const keys = newServer(w);
  const text = JSON.stringify(payload(keys, {}, w.clock));
  assert.equal((await announce(w, keys, { raw: text })).status, 200);
  assert.equal((await announce(w, keys, { raw: text })).status, 409, "the same one twice");
  w.clock.ms += 60000;
  assert.equal((await announce(w, keys, { raw: text })).status, 409, "an old one later");
  assert.equal((await announce(w, keys)).status, 200, "a fresh one");
  const late = JSON.stringify(payload(keys, { ts: w.clock.ms - 180000 }, w.clock));
  assert.equal((await announce(w, keys, { raw: late })).body.error, "clock");
  const ahead = JSON.stringify(payload(keys, { ts: w.clock.ms + 180000 }, w.clock));
  assert.equal((await announce(w, keys, { raw: ahead })).body.error, "clock");
});

test("an unreachable server is not listed; the probe only goes to the source address, once a minute", async () => {
  const w = world({ reachable: false });
  const keys = newServer(w);
  const out = await announce(w, keys);
  assert.equal(out.status, 412);
  assert.equal(out.body.error, "unreachable");
  assert.equal((await list(w)).length, 0);
  w.clock.ms += 10000;
  assert.equal((await announce(w, keys)).body.error, "probe_wait");
  assert.equal(w.probes.length, 1, "no second probe inside a minute");
  w.clock.ms += 60000;
  await announce(w, keys);
  assert.equal(w.probes.length, 2);
  assert.ok(w.probes.every((p) => p.startsWith("203.0.113.7:")));
});

test("a server answering with another key at that address is not listed", async () => {
  const w = world();
  const keys = newServer(w);
  const squatter = serverKeys();
  squatter.cert = fakeCert();
  // The real server there is `keys`; squatter announces from the same address.
  const out = await announce(w, squatter);
  assert.equal(out.status, 412);
});

test("heartbeats do not probe again; moving address does", async () => {
  const w = world();
  const keys = newServer(w);
  await announce(w, keys);
  for (let i = 0; i < 5; i++) {
    w.clock.ms += 60000;
    assert.equal((await announce(w, keys, { fields: { players: i } })).status, 200);
  }
  assert.equal(w.probes.length, 1);
  assert.equal((await list(w))[0].players, 4);
  w.clock.ms += 60000;
  w.servers.set("198.51.100.9|24690", keys);
  assert.equal((await announce(w, keys, { ip: "198.51.100.9" })).status, 200);
  assert.equal(w.probes.length, 2);
  assert.equal((await list(w))[0].address, "198.51.100.9");
});

test("missing three heartbeats drops a server from the list; the cron forgets it", async () => {
  const w = world();
  const keys = newServer(w);
  await announce(w, keys);
  w.clock.ms += (STALE_S + 1) * 1000;
  assert.equal((await list(w)).length, 0);
  w.clock.ms += 86400 * 1000;
  await sweep(w.env, w.clock.ms);
  assert.equal(w.env.DB.raw.prepare("SELECT COUNT(*) AS n FROM servers").get().n, 0);
});

test("private and loopback addresses are never listed", async () => {
  for (const ip of ["192.168.1.5", "10.0.0.2", "172.20.1.1", "127.0.0.1", "100.64.3.3", "169.254.1.1", "::1", "fd00::5", "fe80::1", "::ffff:192.168.0.9"]) {
    assert.ok(privateAddress(ip), ip);
  }
  for (const ip of ["203.0.113.7", "8.8.8.8", "172.32.0.1", "2001:db8::1"]) assert.ok(!privateAddress(ip), ip);
  const w = world();
  const keys = newServer(w, "192.168.1.5");
  const out = await announce(w, keys, { ip: "192.168.1.5" });
  assert.equal(out.status, 403);
  assert.equal(w.probes.length, 0);
});

test("rate limits: per address and in all", async () => {
  const w = world({ limits: { announce: 3 } });
  const keys = newServer(w);
  for (let i = 0; i < 3; i++) {
    await announce(w, keys);
    w.clock.ms += 1000;
  }
  assert.equal((await announce(w, keys)).status, 429);
  // Another address is not held back by this one.
  const other = newServer(w, "198.51.100.20");
  assert.equal((await announce(w, other, { ip: "198.51.100.20" })).status, 200);
  const g = world({ limits: { global: 2 } });
  const a = newServer(g, "198.51.100.1");
  const b = newServer(g, "198.51.100.2");
  const c = newServer(g, "198.51.100.3");
  assert.equal((await announce(g, a, { ip: "198.51.100.1" })).status, 200);
  assert.equal((await announce(g, b, { ip: "198.51.100.2" })).status, 200);
  assert.equal((await announce(g, c, { ip: "198.51.100.3" })).status, 429);
});

test("at most PER_ADDRESS servers from one address", async () => {
  const w = world({ limits: { announce: 100 } });
  for (let i = 0; i < PER_ADDRESS; i++) {
    const keys = newServer(w, "203.0.113.7", 24690 + i * 2);
    assert.equal((await announce(w, keys, { fields: { port: 24690 + i * 2 } })).status, 200);
  }
  const extra = newServer(w, "203.0.113.7", 25000);
  assert.equal((await announce(w, extra, { fields: { port: 25000 } })).body.error, "per_address");
});

test("the list has a cap", async () => {
  const w = world({ limits: { announce: 100000 } });
  // Fill the table straight (making 500 RSA keys would take a while).
  const insert = w.env.DB.raw.prepare(`INSERT INTO servers (id, pubkey, address, port, ts, seen, probed, name, color, motd, players, max_players,
    lobbies, max_lobbies, lobby_size, mods, mods_bytes, enc, cert, fingerprint, protocol, steam)
    VALUES (?, '', ?, 24690, 1, ?, ?, 'x', '', '', 0, 80, 0, 20, 4, 0, 0, 0, '', '', 4, 0)`);
  const now = Math.floor(w.clock.ms / 1000);
  for (let i = 0; i < MAX_SERVERS; i++) insert.run(i.toString(16).padStart(64, "0"), `198.18.${i >> 8}.${i & 255}`, now, now);
  assert.equal((await list(w)).length, MAX_SERVERS);
  const keys = newServer(w);
  assert.equal((await announce(w, keys)).body.error, "full");
});

test("the ban list takes servers off by address or key", async () => {
  const w = world();
  const keys = newServer(w);
  await announce(w, keys);
  assert.equal((await list(w)).length, 1);
  w.env.DB.raw.prepare("INSERT INTO bans (kind, value) VALUES ('id', ?)").run(keys.id);
  assert.equal((await list(w)).length, 0, "gone from the list at once");
  w.clock.ms += 60000;
  assert.equal((await announce(w, keys)).status, 403);
  const v = world();
  const other = newServer(v, "198.51.100.66");
  v.env.DB.raw.prepare("INSERT INTO bans (kind, value) VALUES ('address', '198.51.100.66')").run();
  assert.equal((await announce(v, other, { ip: "198.51.100.66" })).status, 403);
});

test("the list is by players, then by name; no server is put first", async () => {
  const w = world({ limits: { announce: 100 } });
  const a = newServer(w, "198.51.100.1");
  const b = newServer(w, "198.51.100.2");
  const c = newServer(w, "198.51.100.3");
  await announce(w, a, { ip: "198.51.100.1", fields: { players: 5, name: "A" } });
  await announce(w, b, { ip: "198.51.100.2", fields: { players: 50, name: "B" } });
  await announce(w, c, { ip: "198.51.100.3", fields: { players: 5, name: "C" } });
  const shown = await list(w);
  assert.deepEqual(shown.map((s) => s.name), ["B", "A", "C"]);
  assert.ok(shown.every((s) => !("official" in s)));
});

test("payload fields are checked and capped", async () => {
  const w = world({ limits: { announce: 100 } });
  const keys = newServer(w);
  for (const bad of [{ port: 80 }, { lobby_size: 9 }, { players: -1 }, { name: "  " }, { enc: "yes" }, { cert: "not a cert" }, { mods_bytes: 1 << 30 }, { v: 2 }]) {
    w.clock.ms += 1000;
    assert.equal((await announce(w, keys, { fields: bad })).body.error, "payload", JSON.stringify(bad));
  }
  w.clock.ms += 1000;
  const long = await announce(w, keys, { fields: { name: "x".repeat(100), motd: "m".repeat(500), enc: false, cert: "" } });
  assert.equal(long.status, 200);
  const s = (await list(w))[0];
  assert.equal(s.name.length, 24);
  assert.equal(s.motd.length, 160);
  assert.equal(s.fingerprint, "");
  // A body that is too big is refused before anything else.
  const big = new Request("https://list.test/v1/announce", { method: "POST", body: "x".repeat(20000), headers: { "cf-connecting-ip": "203.0.113.7" } });
  assert.equal((await handle(big, w.env, w.deps)).status, 400);
});

test("a server saying goodbye leaves the list", async () => {
  const w = world();
  const keys = newServer(w);
  await announce(w, keys);
  w.clock.ms += 1000;
  const bye = JSON.stringify({ v: 1, ts: w.clock.ms, bye: true });
  assert.equal((await announce(w, keys, { raw: bye })).status, 200);
  assert.equal((await list(w)).length, 0);
});

// ------------------------------------------------------------ the pass

function passWorld() {
  const w = world();
  const { publicKey, privateKey } = generateKeyPairSync("rsa", { modulusLength: 2048 });
  w.env.STEAM_WEB_API_KEY = "test-key";
  w.env.PASS_PRIVATE_KEY = privateKey.export({ type: "pkcs8", format: "pem" });
  w.passPublic = publicKey;
  return w;
}

async function askPass(w, body, ip = "203.0.113.50") {
  const request = new Request("https://list.test/v1/pass", { method: "POST", body: JSON.stringify(body), headers: { "cf-connecting-ip": ip } });
  const response = await handle(request, w.env, w.deps);
  return { status: response.status, body: await response.json() };
}

const SERVER = "ab".repeat(32);

test("a pass is issued for a valid ticket of an owner, signed and bound to the server", async () => {
  const w = passWorld();
  w.steam.tickets.set(`ABCDEF0123456789|${FULL_APP}|${ticketIdentity(SERVER)}`, "76561198000000001");
  w.steam.owners.add("76561198000000001");
  const out = await askPass(w, { ticket: "abcdef0123456789", server: SERVER, app: FULL_APP });
  assert.equal(out.status, 200, JSON.stringify(out.body));
  const [part, sig] = out.body.pass.split(".");
  const text = Buffer.from(part, "base64").toString("utf8");
  assert.ok(createVerify("sha256").update(text).verify(w.passPublic, Buffer.from(sig, "base64")));
  const pass = JSON.parse(text);
  assert.equal(pass.sid, "76561198000000001");
  assert.equal(pass.srv, SERVER);
  assert.equal(pass.ed, "full");
  assert.equal(pass.exp - pass.iat, PASS_SECONDS);
  // The key never goes anywhere but Steam's own host.
  assert.ok(w.steamCalls.every((url) => url.startsWith("https://partner.steam-api.com/")));
});

test("no pass: a bad ticket, a ticket for another server, no ownership", async () => {
  const w = passWorld();
  w.steam.tickets.set(`ABCDEF0123456789|${FULL_APP}|${ticketIdentity(SERVER)}`, "76561198000000001");
  assert.equal((await askPass(w, { ticket: "abcdef0123456789", server: SERVER, app: FULL_APP })).body.error, "not_owned");
  w.steam.owners.add("76561198000000001");
  assert.equal((await askPass(w, { ticket: "abcdef0123456789", server: "cd".repeat(32), app: FULL_APP })).body.error, "ticket");
  assert.equal((await askPass(w, { ticket: "0000000000000000", server: SERVER, app: FULL_APP })).body.error, "ticket");
  assert.equal((await askPass(w, { ticket: "zz", server: SERVER, app: FULL_APP })).status, 400);
  assert.equal((await askPass(w, { ticket: "abcdef0123456789", server: SERVER, app: 730 })).status, 400);
});

test("the demo needs only a valid ticket", async () => {
  const w = passWorld();
  w.steam.tickets.set(`ABCDEF0123456789|${DEMO_APP}|${ticketIdentity(SERVER)}`, "76561198000000002");
  const out = await askPass(w, { ticket: "abcdef0123456789", server: SERVER, app: DEMO_APP });
  assert.equal(out.status, 200);
  assert.equal(JSON.parse(Buffer.from(out.body.pass.split(".")[0], "base64").toString()).ed, "demo");
});

test("passes are rate limited, and refused when the keys are not set", async () => {
  const w = passWorld();
  for (let i = 0; i < 10; i++) await askPass(w, { ticket: "abcdef0123456789", server: SERVER, app: FULL_APP });
  assert.equal((await askPass(w, { ticket: "abcdef0123456789", server: SERVER, app: FULL_APP })).status, 429);
  assert.equal((await askPass(w, { ticket: "abcdef0123456789", server: SERVER, app: FULL_APP }, "203.0.113.51")).status, 403, "another address goes on");
  const bare = world();
  assert.equal((await askPass(bare, { ticket: "abcdef0123456789", server: SERVER, app: FULL_APP })).body.error, "not_set_up");
});
