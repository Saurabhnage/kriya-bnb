import { createHmac, timingSafeEqual } from "node:crypto";

// Signed, stateless tokens for the login cookies. `kind` keeps one type of token from being used as another.

export const MIN_SECRET_LENGTH = 32;

const mac = (body: string, secret: string) => createHmac("sha256", secret).update(body).digest("base64url");

/** Constant-time string comparison. */
export function safeEqual(a: string, b: string): boolean {
  const x = Buffer.from(a);
  const y = Buffer.from(b);
  return x.length === y.length && timingSafeEqual(x, y);
}

export function signToken(kind: string, value: string, secret: string, ttlSec: number, now = Date.now()): string {
  const body = Buffer.from(JSON.stringify({ kind, value, exp: now + ttlSec * 1000 })).toString("base64url");
  return `${body}.${mac(body, secret)}`;
}

/** The token's value, or null if it is missing, forged, expired or of another kind. */
export function readToken(kind: string, token: string | undefined, secret: string, now = Date.now()): string | null {
  const [body, sig, extra] = (token ?? "").split(".");
  if (!body || !sig || extra !== undefined || !safeEqual(sig, mac(body, secret))) return null;
  try {
    const p = JSON.parse(Buffer.from(body, "base64url").toString("utf8")) as { kind?: unknown; value?: unknown; exp?: unknown };
    if (p.kind !== kind || typeof p.value !== "string" || typeof p.exp !== "number" || p.exp <= now) return null;
    return p.value;
  } catch {
    return null;
  }
}

export function readCookie(header: string | null, name: string): string | undefined {
  for (const part of (header ?? "").split(";")) {
    const i = part.indexOf("=");
    if (i > 0 && part.slice(0, i).trim() === name) return part.slice(i + 1).trim();
  }
  return undefined;
}
