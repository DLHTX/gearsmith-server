import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { cleanText, cleanColor } from "../src/text.js";

const cases = JSON.parse(readFileSync(new URL("./text_cases.json", import.meta.url), "utf8"));

test("clean_text agrees with the shared cases (the game checks the same file)", () => {
  for (const item of cases.text) assert.equal(cleanText(item.in, item.most), item.out, JSON.stringify(item.in));
});

test("clean_color agrees with the shared cases", () => {
  for (const item of cases.color) assert.equal(cleanColor(item.in), item.out, JSON.stringify(item.in));
});

test("a lone surrogate never passes", () => {
  assert.equal(cleanText("a\ud800b", 24), "ab");
});
