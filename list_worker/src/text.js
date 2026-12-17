// The same text rules as RelayProtocol.clean_text / clean_color
// (./relay_protocol.gd). test/text_cases.json is checked by both
// sides (test/text.test.mjs here, tests/net/relay_list_test.gd in the game),
// so a name the server sends looks the same in the list and in the game.

// Godot strings are code points; so is this (for..of walks code points).
// Godot's strip_edges takes off everything <= 32 at the ends; after the
// control characters are out only the space is left of those.
export function cleanText(value, most) {
  if (typeof value !== "string") return "";
  const kept = [];
  for (const ch of value) {
    const code = ch.codePointAt(0);
    if (code < 32 || code === 127 || (code >= 0x200b && code <= 0x200f) || code === 0x2028 || code === 0x2029 || code === 0xfeff) continue;
    if (code === 91 || code === 93) continue; // [ ]: no markup in anyone's name
    // A lone surrogate cannot come out of Godot's UTF-8 reader; never pass one on.
    if (code >= 0xd800 && code <= 0xdfff) continue;
    kept.push(ch);
  }
  let from = 0;
  let to = kept.length;
  while (from < to && kept[from] === " ") from++;
  while (to > from && kept[to - 1] === " ") to--;
  return kept.slice(from, Math.min(to, from + Math.max(0, most))).join("");
}

// "#rrggbb" or "".
export function cleanColor(value) {
  if (typeof value !== "string") return "";
  // strip_edges: everything <= 32 at either end.
  let text = value;
  let from = 0;
  let to = text.length;
  while (from < to && text.charCodeAt(from) <= 32) from++;
  while (to > from && text.charCodeAt(to - 1) <= 32) to--;
  text = text.slice(from, to).toLowerCase();
  return /^#[0-9a-f]{6}$/.test(text) ? text : "";
}

// Limits shared with relay_protocol.gd.
export const NAME_MOST = 24;
export const MOTD_MOST = 160;
