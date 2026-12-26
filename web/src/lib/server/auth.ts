import "server-only";
import { getAddress, verifyMessage, type Address, type Hex } from "viem";
import { generateSiweNonce, parseSiweMessage, validateSiweMessage } from "viem/siwe";
import { CHAIN_ID, DEMO_MODE, DEMO_VIEW_ADDRESS } from "../config";
import { MIN_SECRET_LENGTH, readCookie, readToken, safeEqual, signToken } from "../session";
import { publicClient } from "./chain";

// Who may call which API route:
// - a wallet owner, for their own mandate: signs one free message (Sign-In with Ethereum), then holds a cookie
// - the scheduler / Chainlink CRE workflow: `Authorization: Bearer <KEEPER_SECRET>`
// - anyone, for the public demo mandate only, and only in demo mode

const SESSION = "kriya_session";
const NONCE = "kriya_nonce";
const SESSION_TTL = 24 * 3600;
const NONCE_TTL = 10 * 60;

export class HttpError extends Error {
  constructor(
    readonly status: number,
    message: string,
  ) {
    super(message);
  }
}

function secret(name: "SESSION_SECRET" | "KEEPER_SECRET"): string {
  const value = process.env[name]?.trim() ?? "";
  if (value.length < MIN_SECRET_LENGTH) throw new HttpError(503, `${name} is not set on the server (at least ${MIN_SECRET_LENGTH} characters)`);
  return value;
}

const cookie = (name: string, value: string, maxAge: number) =>
  `${name}=${value}; Path=/api; HttpOnly; SameSite=Strict; Max-Age=${maxAge}${process.env.NODE_ENV === "production" ? "; Secure" : ""}`;

export function startLogin(): { nonce: string; cookies: string[] } {
  const nonce = generateSiweNonce();
  return { nonce, cookies: [cookie(NONCE, signToken("nonce", nonce, secret("SESSION_SECRET"), NONCE_TTL), NONCE_TTL)] };
}

/** Check a signed login message and return the address it proves, with the session cookie. */
export async function finishLogin(request: Request, message: string, signature: Hex): Promise<{ address: Address; cookies: string[] }> {
  const key = secret("SESSION_SECRET");
  const nonce = readToken("nonce", readCookie(request.headers.get("cookie"), NONCE), key);
  if (!nonce) throw new HttpError(401, "Login expired. Try again.");
  const parsed = parseSiweMessage(message);
  // the message must be for this site, this chain and this login attempt
  const valid = validateSiweMessage({ message: parsed, domain: request.headers.get("host") ?? "", nonce });
  if (!valid || !parsed.address || parsed.chainId !== CHAIN_ID) throw new HttpError(401, "Login message is not valid for this site");
  const address = getAddress(parsed.address);
  const args = { address, message, signature };
  // ordinary wallets are checked offline; smart-contract wallets (ERC-1271) need the chain
  const signed = (await verifyMessage(args).catch(() => false)) || (await publicClient.verifyMessage(args).catch(() => false));
  if (!signed) throw new HttpError(401, "Login signature does not match the wallet");
  return { address, cookies: [cookie(SESSION, signToken("session", address, key, SESSION_TTL), SESSION_TTL), cookie(NONCE, "", 0)] };
}

export const logoutCookies = () => [cookie(SESSION, "", 0)];

/** The logged-in wallet, or null. */
export function sessionAddress(request: Request): Address | null {
  const token = readCookie(request.headers.get("cookie"), SESSION);
  if (!token) return null;
  return readToken("session", token, secret("SESSION_SECRET")) as Address | null;
}

/** True for the scheduler / CRE workflow. A wrong bearer token is an error, never an anonymous caller. */
export function isService(request: Request): boolean {
  const header = request.headers.get("authorization");
  if (header === null) return false;
  if (!safeEqual(header, `Bearer ${secret("KEEPER_SECRET")}`)) throw new HttpError(401, "Wrong service credentials");
  return true;
}

export function requireLogin(request: Request): Address {
  const address = sessionAddress(request);
  if (!address) throw new HttpError(401, "Log in with your wallet first");
  return address;
}

const same = (a: string, b: string) => a.toLowerCase() === b.toLowerCase();

/** The caller may act for `user`: its owner, or anyone for the public demo mandate in demo mode. */
export function requireOwner(request: Request, user: Address): void {
  if (DEMO_MODE && DEMO_VIEW_ADDRESS && same(user, DEMO_VIEW_ADDRESS)) return;
  if (!same(requireLogin(request), user)) throw new HttpError(403, "You can only do this for your own mandate");
}

export function requireDemoMode(): void {
  if (!DEMO_MODE) throw new HttpError(403, "Demo controls are off on this deployment");
}

/** One Cournot result changes the risk scores every mandate shares: operators only, outside demo mode. */
export function requireOperator(request: Request): void {
  const address = requireLogin(request);
  if (DEMO_MODE) return;
  const operators = (process.env.OPERATOR_ADDRESSES ?? "").split(",").map((a) => a.trim()).filter(Boolean);
  if (!operators.some((a) => same(a, address))) throw new HttpError(403, "Only the operator can change shared risk scores");
}
