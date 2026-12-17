// Test doubles: D1 on node:sqlite (the real migrations), a rate limiter
// like Cloudflare's binding, and a server's RSA key pair made the way the
// Godot server signs (PKCS#1 v1.5, SHA-256).
import { DatabaseSync } from "node:sqlite";
import { readFileSync, readdirSync } from "node:fs";
import { generateKeyPairSync, createSign, createHash, randomBytes } from "node:crypto";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const here = dirname(fileURLToPath(import.meta.url));

export function fakeD1() {
  const db = new DatabaseSync(":memory:");
  const folder = join(here, "..", "migrations");
  for (const file of readdirSync(folder).sort()) db.exec(readFileSync(join(folder, file), "utf8"));
  const statement = (sql, params = []) => ({
    bind: (...values) => statement(sql, values),
    first: async () => db.prepare(sql).get(...params) ?? null,
    all: async () => ({ results: db.prepare(sql).all(...params) }),
    run: async () => {
      const out = db.prepare(sql).run(...params);
      return { meta: { changes: out.changes } };
    },
  });
  return { prepare: (sql) => statement(sql), raw: db };
}

export function fakeLimiter(limit) {
  const counts = new Map();
  return {
    counts,
    limit: async ({ key }) => {
      const n = (counts.get(key) || 0) + 1;
      counts.set(key, n);
      return { success: n <= limit };
    },
  };
}

export function serverKeys() {
  const { publicKey, privateKey } = generateKeyPairSync("rsa", { modulusLength: 2048 });
  const spki = publicKey.export({ type: "spki", format: "der" });
  return {
    privateKey,
    key: spki.toString("base64"),
    id: createHash("sha256").update(spki).digest("hex"),
    sign: (text) => createSign("sha256").update(Buffer.from(text, "utf8")).sign(privateKey).toString("base64"),
  };
}

// A self-signed-looking certificate PEM: the Worker only hashes its DER.
export function fakeCert() {
  const der = randomBytes(700);
  const body = der.toString("base64").replace(/(.{64})/g, "$1\n");
  return {
    pem: `-----BEGIN CERTIFICATE-----\n${body}\n-----END CERTIFICATE-----\n`,
    print: createHash("sha256").update(der).digest("hex").toUpperCase(),
  };
}
