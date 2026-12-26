// Who can call what, on a server with demo mode OFF (as on a real deployment). Every route that spends gas or
// credits, or changes shared state, must refuse strangers and other people's wallets.
// Needs the same setup as e2e.mjs, but without NEXT_PUBLIC_DEMO_MODE, and with KEEPER_SECRET in this process too.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { mnemonicToAccount } from "viem/accounts";
import { login } from "./e2e-login.mjs";

const API = process.env.E2E_API ?? "http://localhost:3001";
const SECRET = process.env.KEEPER_SECRET;
assert.ok(SECRET, "KEEPER_SECRET");
const dep = JSON.parse(readFileSync(new URL("../../contracts/deployments/31337.json", import.meta.url), "utf8"));
const account = (addressIndex) => mnemonicToAccount("test test test test test test test test test test test junk", { addressIndex });
const alice = account(5); // also the public demo mandate, which must get no special treatment here
const mallory = account(7);

const post = async (path, body, headers = {}) =>
  (await fetch(API + path, { method: "POST", headers: { "content-type": "application/json", ...headers }, body: JSON.stringify(body) })).status;
let passed = 0;
const step = async (name, fn) => {
  process.stdout.write(`• ${name} … `);
  await fn();
  passed++;
  console.log("ok");
};

const forAlice = { user: alice.address };
const ownerRoutes = ["/api/keeper/run", "/api/agent/propose", "/api/agent/execute"];
const loginRoutes = [["/api/market/refresh", {}], ["/api/market/brief", {}], ["/api/market/cournot", { action: "resolve", claim: "x" }]];
const demoRoutes = [["/api/risk-feed", { strategy: dep.strategyB, risk: 0 }], ["/api/risk-feed", { reset: true }], ["/api/agent/guardrail", forAlice]];

await step("strangers are refused on every protected route", async () => {
  for (const r of ownerRoutes) assert.equal(await post(r, forAlice), 401, r);
  for (const [r, body] of loginRoutes) assert.equal(await post(r, body), 401, r);
  for (const [r, body] of demoRoutes) assert.equal(await post(r, body), 403, r);
});

const { status, cookie: malloryCookie } = await login(API, mallory);
await step("a wallet logs in with one signature", async () => {
  assert.equal(status, 200);
  const me = await (await fetch(`${API}/api/auth`, { headers: { cookie: malloryCookie } })).json();
  assert.equal(me.address, mallory.address);
});

await step("a logged-in wallet cannot act on someone else's mandate, or run the loop for everyone", async () => {
  for (const r of ownerRoutes) assert.equal(await post(r, forAlice, { cookie: malloryCookie }), 403, r);
  assert.equal(await post("/api/keeper/run", {}, { cookie: malloryCookie }), 400);
});

await step("demo controls stay off even when logged in, and only operators can change shared risk scores", async () => {
  for (const [r, body] of demoRoutes) assert.equal(await post(r, body, { cookie: malloryCookie }), 403, r);
  assert.equal(await post("/api/market/cournot", { action: "assess", claim: "x", marketIds: ["1"] }, { cookie: malloryCookie }), 403);
});

await step("bad logins are refused: other signer, other site, other chain, other nonce, forged cookie", async () => {
  assert.equal((await login(API, alice, { signer: mallory })).status, 401);
  assert.equal((await login(API, alice, { domain: "evil.example" })).status, 401);
  assert.equal((await login(API, alice, { chainId: 56 })).status, 401);
  assert.equal((await login(API, alice, { nonce: "0123456789abcdef" })).status, 401);
  const [, sig] = malloryCookie.split("=")[1].split(".");
  const body = Buffer.from(JSON.stringify({ kind: "session", value: alice.address, exp: Date.now() + 1e6 })).toString("base64url");
  assert.equal(await post("/api/keeper/run", forAlice, { cookie: `kriya_session=${body}.${sig}` }), 401);
});

await step("only the right service secret can run the loop for everyone", async () => {
  assert.equal(await post("/api/keeper/run", {}, { authorization: "Bearer wrong" }), 401);
  assert.equal(await post("/api/keeper/run", {}, { authorization: `Bearer ${SECRET}` }), 200);
});

console.log(`\n${passed} access checks passed`);
