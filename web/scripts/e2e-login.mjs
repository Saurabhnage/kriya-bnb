// Log a test account in the way the dashboard does (Sign-In with Ethereum) and return its Cookie header.
import { createSiweMessage } from "viem/siwe";

const cookies = (res) => res.headers.getSetCookie().map((c) => c.split(";")[0]).filter((c) => !c.endsWith("="));

/** Overrides let the access tests send a login that must be refused. Returns { status, cookie }. */
export async function login(api, account, { signer = account, chainId = 31337, domain = new URL(api).host, nonce: fakeNonce } = {}) {
  const start = await fetch(`${api}/api/auth?nonce=1`);
  const { nonce } = await start.json();
  const message = createSiweMessage({ address: account.address, chainId, domain, uri: api, nonce: fakeNonce ?? nonce, version: "1" });
  const res = await fetch(`${api}/api/auth`, {
    method: "POST",
    headers: { "content-type": "application/json", cookie: cookies(start).join("; ") },
    body: JSON.stringify({ message, signature: await signer.signMessage({ message }) }),
  });
  return { status: res.status, cookie: cookies(res).join("; ") };
}
