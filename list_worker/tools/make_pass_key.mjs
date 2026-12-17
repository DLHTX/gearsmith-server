// Makes the pass key pair once (koray, before going live):
//   node tools/make_pass_key.mjs <folder outside the repository>
// writes pass_private.pem (PKCS#8; goes into the Worker as the secret
// PASS_PRIVATE_KEY, then delete the file or keep it offline) and
// pass_public.pem (copy it to ./pass_public.pem and commit: every
// relay with require_steam = true checks passes with it).
import { generateKeyPairSync } from "node:crypto";
import { writeFileSync, existsSync } from "node:fs";
import { join, resolve } from "node:path";

const folder = process.argv[2];
if (!folder) {
  console.error("usage: node tools/make_pass_key.mjs <folder outside the repository>");
  process.exit(2);
}
const privatePath = join(resolve(folder), "pass_private.pem");
if (existsSync(privatePath)) {
  console.error(`${privatePath} exists already: not replaced (every relay trusts the public half)`);
  process.exit(1);
}
const { publicKey, privateKey } = generateKeyPairSync("rsa", { modulusLength: 2048 });
writeFileSync(privatePath, privateKey.export({ type: "pkcs8", format: "pem" }), { mode: 0o600 });
writeFileSync(join(resolve(folder), "pass_public.pem"), publicKey.export({ type: "spki", format: "pem" }));
console.log(`wrote ${privatePath} and pass_public.pem beside it`);
console.log("next: npx wrangler secret put PASS_PRIVATE_KEY < pass_private.pem   (in list_worker)");
console.log("      copy pass_public.pem to ./pass_public.pem");
