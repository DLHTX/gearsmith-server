// Is the server really there? A Worker cannot send UDP (the game's port),
// but it can open a TCP connection (cloudflare:sockets connect()). A public
// server also listens on TCP on the same port number (server_list.gd) and
// answers one line: the nonce asked for, signed with its own key. So a
// listing proves (a) the address is the one the announcement came from
// (the listing takes the request's source address, it is never typed in),
// (b) that address takes connections from the internet on that port, and
// (c) the program answering there holds the key the listing is under.
//
// Only the address that asked is ever connected to (nobody can point the
// probe at a third party), at most once a minute per address and port
// (app.js), with one line of ~50 bytes each way.

export const PROBE_TAG = "GSPROBE1";
export const PROBE_WAIT_MS = 4000;
const LINE_MOST = 1024;

// What the server signs for a nonce.
export function probeText(nonce, id) {
  return `gearsmith-probe|${nonce}|${id}`;
}

// The real probe (Cloudflare only): the server's reply line, or throws.
export async function tcpProbe(address, port, nonce) {
  const { connect } = await import("cloudflare:sockets");
  const socket = connect({ hostname: address, port });
  const timer = new Promise((_, reject) => setTimeout(() => reject(new Error("timeout")), PROBE_WAIT_MS));
  try {
    return await Promise.race([exchange(socket, nonce), timer]);
  } finally {
    try {
      socket.close();
    } catch {
      // gone already
    }
  }
}

async function exchange(socket, nonce) {
  const writer = socket.writable.getWriter();
  await writer.write(new TextEncoder().encode(`${PROBE_TAG} ${nonce}\n`));
  const reader = socket.readable.getReader();
  const decoder = new TextDecoder();
  let text = "";
  while (text.length < LINE_MOST) {
    const { value, done } = await reader.read();
    if (done) break;
    text += decoder.decode(value, { stream: true });
    const end = text.indexOf("\n");
    if (end >= 0) return text.slice(0, end);
  }
  throw new Error("no answer");
}
