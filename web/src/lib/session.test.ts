import test from "node:test";
import assert from "node:assert/strict";
import { readCookie, readToken, signToken } from "./session";
import { resolveDemoMode } from "./demo";

const SECRET = "a".repeat(32);

test("a session token round-trips until it expires", () => {
  const t = signToken("session", "0xabc", SECRET, 60, 1_000);
  assert.equal(readToken("session", t, SECRET, 2_000), "0xabc");
  assert.equal(readToken("session", t, SECRET, 61_000), null);
});

test("forged, foreign and malformed tokens are refused", () => {
  const t = signToken("session", "0xabc", SECRET, 60);
  const forged = Buffer.from(JSON.stringify({ kind: "session", value: "0xdef", exp: Date.now() + 1e6 })).toString("base64url");
  assert.equal(readToken("session", `${forged}.${t.split(".")[1]}`, SECRET), null);
  assert.equal(readToken("session", t, "b".repeat(32)), null);
  assert.equal(readToken("session", signToken("nonce", "0xabc", SECRET, 60), SECRET), null, "a nonce is not a session");
  for (const bad of [undefined, "", ".", "a.b", `${t}.x`]) assert.equal(readToken("session", bad, SECRET), null);
});

test("cookies are read by exact name", () => {
  assert.equal(readCookie("xkriya=1; kriya=2; other=3", "kriya"), "2");
  assert.equal(readCookie(null, "kriya"), undefined);
});

test("demo mode is off unless switched on, and never starts on mainnet", () => {
  assert.equal(resolveDemoMode(undefined, 97), false);
  assert.equal(resolveDemoMode("true", 97), false);
  assert.equal(resolveDemoMode("on", 97), true);
  assert.equal(resolveDemoMode("off", 56), false);
  assert.throws(() => resolveDemoMode("on", 56), /mainnet/);
});
