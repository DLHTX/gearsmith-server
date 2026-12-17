// Signatures: RSA 2048, PKCS#1 v1.5 over SHA-256, on both sides.
//
// Why not Ed25519 (the first plan): the server is a Godot program, and
// Godot's Crypto (mbedTLS) has no Ed25519 at all (a PKCS#8 Ed25519 key does
// not even load: "Error parsing key -15488", checked 2026-12-16 on 4.6.1),
// and it cannot make an EC key either. RSA is the one kind Godot both makes
// (Crypto.generate_rsa, ~20 ms) and signs with natively, and WebCrypto in
// the Worker verifies and signs it natively. The cost is size (a 256-byte
// signature, a 294-byte public key), a few hundred bytes a minute a server.

const enc = new TextEncoder();

export function b64ToBytes(text) {
  if (typeof text !== "string" || !/^[A-Za-z0-9+/]*={0,2}$/.test(text) || text.length % 4 !== 0) return null;
  try {
    const raw = atob(text);
    const out = new Uint8Array(raw.length);
    for (let i = 0; i < raw.length; i++) out[i] = raw.charCodeAt(i);
    return out;
  } catch {
    return null;
  }
}

export function bytesToB64(bytes) {
  let raw = "";
  const view = new Uint8Array(bytes);
  for (let i = 0; i < view.length; i += 0x8000) raw += String.fromCharCode(...view.subarray(i, i + 0x8000));
  return btoa(raw);
}

export async function sha256Hex(bytes) {
  const digest = await crypto.subtle.digest("SHA-256", typeof bytes === "string" ? enc.encode(bytes) : bytes);
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

const RSA = { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" };

// A server's public key (SubjectPublicKeyInfo DER, base64) -> a CryptoKey,
// or null when it is not an RSA key of 2048 to 4096 bits.
export async function importServerKey(spkiB64) {
  const der = b64ToBytes(spkiB64);
  if (!der || der.length < 200 || der.length > 600) return null;
  try {
    const key = await crypto.subtle.importKey("spki", der, RSA, false, ["verify"]);
    const bits = key.algorithm.modulusLength;
    return bits >= 2048 && bits <= 4096 ? { key, der } : null;
  } catch {
    return null;
  }
}

export async function verify(key, text, sigB64) {
  const sig = b64ToBytes(sigB64);
  if (!sig || sig.length < 128 || sig.length > 512) return false;
  try {
    return await crypto.subtle.verify(RSA, key, sig, enc.encode(text));
  } catch {
    return false;
  }
}

// PEM (PKCS#8 "PRIVATE KEY") -> a signing CryptoKey.
export async function importPrivatePem(pem) {
  const body = String(pem).replace(/-----[A-Z ]+-----/g, "").replace(/\s+/g, "");
  const der = b64ToBytes(body);
  if (!der) throw new Error("PASS_PRIVATE_KEY is not a PKCS#8 PEM");
  return crypto.subtle.importKey("pkcs8", der, RSA, false, ["sign"]);
}

export async function sign(key, text) {
  return bytesToB64(await crypto.subtle.sign(RSA, key, enc.encode(text)));
}

// A certificate in PEM -> SHA-256 of its DER, 64 upper-case hex digits
// (RelayProtocol.fingerprint), "" when it is not one.
export async function certFingerprint(pem) {
  if (typeof pem !== "string" || pem.length > 4096) return "";
  const begin = pem.indexOf("-----BEGIN CERTIFICATE-----");
  const end = pem.indexOf("-----END CERTIFICATE-----");
  if (begin < 0 || end <= begin) return "";
  const der = b64ToBytes(pem.slice(begin + 27, end).replace(/[\r\n]/g, "").trim());
  if (!der || der.length < 100) return "";
  return (await sha256Hex(der)).toUpperCase();
}
